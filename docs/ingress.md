# APISIX 公共接入层部署与热更运维指南

本手册说明 `skynet_infra` 托管的 Apache APISIX 3.21.0 Standalone JSON 公共接入层架构、与运维 7 层 LB 的协同基线、冷启动步骤、热更新与重启边界，以及与游戏侧 Gate 在线扩缩容的协同顺序。

## 一、架构与网络边界（`7 层 LB → APISIX → Gate`）

- **7 层 LB 终结域名与 TLS**：公网域名与 HTTPS/WSS 证书统一由运维在云厂商 7 层 LB（如腾讯云 CLB / 阿里云 ALB）上维护，并将游戏入口域名转发至 2～3 台内网接入机的 `9080` 端口；APISIX 自身**不维护任何 TLS 证书**，同时突破云厂商 7 层 LB 转发规则条数上限（支持无限个项目与大区路径）。
- **无状态 Standalone JSON 模式**：固定镜像 `apache/apisix:3.21.0-debian`（支持通过 `IMAGE_PREFIX` 统一切换内网镜像私仓，非空须以 `/` 结尾；无 `etcd`、无 Admin API `9180`），静态配置位于 [ingress/config.yaml](../ingress/config.yaml) 与 [ingress/entrypoint.sh](../ingress/entrypoint.sh)，动态路由与 Upstream 节点池由 [ingress/apisix-ctl.sh](../ingress/apisix-ctl.sh) 原子合成到仓外 `<INGRESS_HOME>/live/apisix.json`（不含任何私钥，统一 `0644`）。
- **零配置真实 IP 透传**：云安全组保证运维 7 层 LB 是访问接入机 `9080` 的唯一入口。[ingress/config.yaml](../ingress/config.yaml) 静态设置 `real_ip_header: X-Forwarded-For`、`real_ip_recursive: "off"` 与 `real_ip_from: ["0.0.0.0/0"]`——跨云无需配置或同步 LB 网段，始终取 LB 追加在最右侧的玩家真实 IP（客户端伪造前序头无效），避免所有玩家在 Gate 侧被聚合为同一个 LB 内网 IP 触发单 IP 限流。
- **精确路径原样转发**：每个游戏物理大区经 `apisix-ctl.sh gate-add` 维护精确 Route `/g/<APP_NAME>/area_<AREA_ID>/ws`（`enable_websocket: true`，**禁用 `proxy-rewrite`**），转发至该大区等价 Gate Upstream 池（`least_conn`、`timeout: connect 5s / send 120s / read 120s`、`checks.active.type = tcp` 直探 Gate WS 端口）。
- **安全组与端口红线**：
  - 接入机 `9080` 默认绑定 `0.0.0.0`，由云安全组**仅放行运维 7 层 LB**；严禁将内部端口 `9090`（Control API）、`9091`、`9092`（Prometheus 指标）或 `9180` 映射到宿主机。
  - Alloy 直接从容器内网抓取 `9092/apisix/prometheus/metrics`（标注 `skynet.metrics.port: "9092"`）。
  - 内部版本探针 `/_ingress/rev` 经 `realip_remote_addr == 127.0.0.1` 仅允许容器本机回环访问，外部即使伪造 `X-Forwarded-For: 127.0.0.1` 也会返回 `404`。

### 给运维的 7 层 LB 基线配置清单（上线必核对）

| 配置项 | 建议基线 | 原因 |
| --- | --- | --- |
| **WebSocket 支持** | 开启（HTTP/1.1 Upgrade 透传） | 游戏全链路走 WebSocket 长连接 |
| **长连接空闲超时** | **≥ 90～120s**（推荐 `120s`） | 配合游戏客户端 `20～25s` 发送一次 `PingReq` 与 APISIX `send/read=120s`，避免 LB 默认短超时误断正常在线玩家 |
| **X-Forwarded-For** | 开启（默认附加客户端真实 IP 到最右侧） | APISIX 与 Gate 仅采信最右侧真实玩家 IP，防单 IP 连接上限误踢 |
| **健康检查** | TCP 探测接入机 `9080` | 接入机宕机自动摘除 |
| **安全组白名单** | 接入机 `9080` 仅放行 LB 来源 | 保证内网明文转发与 `real_ip_from: 0.0.0.0/0` 安全边界 |

---

## 二、冷启动与新增接入机步骤

1. 在维护机显式指定仓外 `INGRESS_HOME`（绝对路径，禁止落在程序仓库目录内），初始化空路由清单：
   ```sh
   INGRESS_HOME=<仓外目录> sh ingress/apisix-ctl.sh render --init
   ```
2. 将 `<INGRESS_HOME>/live/apisix.json` 分发至目标接入机的 `INGRESS_LIVE_DIR`。
3. 在接入机启动 `prod-apisix-<序号>`（支持运维平台直接注入 `APISIX_NODE_NAME` 与 `INGRESS_LIVE_DIR` 环境变量，也可用 `init` 生成本地文件）：
   ```sh
   sh run.sh --project-dir <状态目录> prod-apisix-1 init
   # 核对 <状态目录>/envs/prod-apisix-1.local.env 后核验并启动
   sh run.sh --project-dir <状态目录> prod-apisix-1 check
   sh run.sh --project-dir <状态目录> prod-apisix-1 up
   ```
4. 在维护机配置 `<INGRESS_HOME>/state/hosts.list`（每行 `ssh name=apisix_1 host=ops@10.0.0.11 live=/path/to/ingress/live container=...`），执行 `apisix-ctl.sh status` 全量核验通过后再将接入机加入 7 层 LB。

---

## 三、`apisix-ctl.sh` 热更新与重启边界

- **在线热生效（不断开老连接）**：`gate-add`、`gate-move`、`gate-remove`、`apply` 均在单机文件锁保护下按序灰度分发至 `hosts.list` 全部接入机（自动 `mtime+1s`、校验 `/_ingress/rev` 与 Control API `/v1/routes` & `/v1/upstreams`）；任一台失败自动回滚复验并熔断停止后续分发，未收敛期间禁止叠加任何新变更，修复后执行 `apply` 收敛。
- **需要重启容器的变更**：修改静态配置 [ingress/config.yaml](../ingress/config.yaml)（端口、连接数、worker 数等）仍须逐台摘除 LB 后重启容器。
- **与游戏侧 Gate 扩缩容协同顺序**：
  - **在线加 Gate**：先在游戏侧拉起新 Gate 并确认 `/healthz = 200`、`gate_ws_listening == 1`、`gate_accepting_games > 0`，再执行 `apisix-ctl.sh gate-add <APP_NAME> <AREA_ID> <GATE_NODE> <私网ip:port>`（支持 `10/8`、`100.64/10`、`172.16-31/12`、`192.168/16`）；
  - **在线迁 Gate**：停旧 Gate、同名新址起服核验后执行 `apisix-ctl.sh gate-move <APP_NAME> <AREA_ID> <GATE_NODE> <旧ip:port> <新ip:port>`；
  - **在线减 Gate**：**必须先执行 `apisix-ctl.sh gate-remove <APP_NAME> <AREA_ID> <GATE_NODE> <当前ip:port>` 并确认全部接入机收敛生效后**，再在游戏侧对目标 Gate 执行 `stop` / `down`。
- **真实客户端 IP 验收**：正式上云前须经运维 7 层 LB 发起 `wss://` 登录，核验游戏日志 `[audit]` 中的 `ip` 为玩家真实公网 IP（不是 LB 内网 IP，且伪造左侧 `X-Forwarded-For` 无效）。

### 开发环境快捷入口与 macOS 单机联调（`data,ingress` 同机）

开发环境统一通过 `run.sh` 的 `dev ingress` 包装入口操作 `apisix-ctl.sh`（自动读取 `<状态目录>/envs/ingress.local.env` 中的 `INGRESS_HOME`）：

```sh
# Linux 共享开发机直接登记宿主机私网 IP + PORT_FIX 端口
sh run.sh --project-dir <状态目录> dev ingress gate-add <APP_NAME> <AREA_ID> gate <私网IP>:<PORT>
sh run.sh --project-dir <状态目录> dev ingress status
```

`apisix-ctl.sh gate-add` 仅接受接入机可达的私网字面 IPv4（拒绝 `127.0.0.1`、`0.0.0.0` 与主机名）。单机开发可直接连 Gate 回环端口。需要验证 APISIX 时，使用以下命令自动按 Compose 项目和 `skynet.node` 标签定位运行中的默认 Gate，连接该区网络并登记容器内网地址。该方式仅适用于同一个 Docker 引擎的开发环境。

```sh
# 先在目标游戏仓启动三节点，再回到 infra 仓
sh run.sh --project-dir <状态目录> dev ingress local-add aurora 2
sh run.sh --project-dir <状态目录> dev ingress status
# 下线或清库前，先摘路由并断开 APISIX 与本区网络，再在游戏仓执行 down 或 reset-db
sh run.sh --project-dir <状态目录> dev ingress local-remove aurora 2
```

游戏重新启动后再次执行 `local-add`。同一地址可重复登记。若 Gate 已重建且 IP 改变，先用 `status` 确认原地址，再用 `gate-move` 核对并迁移，`local-add` 不会覆盖已登记的其他地址。若 APISIX 本身重建，须对各区重新执行 `local-add` 恢复网络连接。跨机环境使用稳定私网地址和宿主机端口。
