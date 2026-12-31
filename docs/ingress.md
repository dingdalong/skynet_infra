# APISIX 公共接入层部署、权限与热更运维指南

本手册说明 `skynet_infra` 托管的 Apache APISIX 3.21.0 Standalone JSON 公共接入层架构、私钥权限红线、冷启动步骤、热更新与重启边界，以及与游戏侧 Gate 在线扩缩容的协同顺序。

## 一、架构与网络边界（`CLB → APISIX → Gate`）

- **四层透传入口**：公网入口统一采用**多可用区性能容量型四层 TCP CLB**（透传玩家真实源 IP，兼容前置四层高防），仅转发至 2～3 台接入机私网 `9443`（APISIX WSS）。
- **无状态 Standalone JSON 模式**：固定镜像 `apache/apisix:3.21.0-debian`（无 `etcd`、无 Admin API `9180`），静态配置位于 [ingress/config.yaml](../ingress/config.yaml) 与 [ingress/entrypoint.sh](../ingress/entrypoint.sh)，动态路由、Upstream 节点池与 TLS 证书由 [ingress/apisix-ctl.sh](../ingress/apisix-ctl.sh) 原子合成到仓外 `<INGRESS_HOME>/live/apisix.json` 与 `ssl_metrics.prom`。
- **精确路径原样转发**：每个游戏物理大区经 `apisix-ctl.sh gate-add` 维护精确 Route `/g/<APP_NAME>/area_<AREA_ID>/ws`（`enable_websocket: true`，**禁用 `proxy-rewrite`**），转发至该大区等价 Gate Upstream 池（`least_conn`、`timeout: connect 5s / send 120s / read 120s`、`checks.active.type = tcp` 直探 Gate WS 端口）。
- **安全组与端口红线**：
  - 接入机仅放行 CLB → 私网 `9443`；严禁公网直连或映射 `9080`（正式服）、`9090`（Control API）、`9091`（合并指标）、`9092`（内置指标）与 `9180`。
  - 合并指标端口 `9091/apisix/prometheus/metrics`（仅容器内供同机 Alloy 抓取）合并暴露 APISIX 自身指标与 `ingress_ssl_cert_expiry_timestamp_seconds`（标签 `ssl_id`、`sni`）；上游抓取失败或 `ssl_metrics.prom` 缺失/为空时直接返回 `502` 不静默，配合 Prometheus 15 天（warning）/ 5 天（critical）到期告警。

---

## 二、UID 636、私钥权限（`0600` / `0640`）与仓外隔离

APISIX 容器默认以 **`uid 636`** 运行；`live/apisix.json` 含 TLS 私钥，**严格执行 `0600` 或 `0640`（无 `0644` 兜底）**；`INGRESS_HOME` 与 `INGRESS_LIVE_DIR` 必须为**绝对路径**，且 `apisix-ctl.sh` 与 `run.sh` 强制拦截任何指向程序仓库目录内（含符号链接目标）的 `INGRESS_HOME`、`certs/`、`state/`、`live/`、`--out-dir`、`INGRESS_LIVE_DIR` 或本地 `live` 目录：

| 运行环境 | 推荐权限参数 | 最终文件权限 |
| --- | --- | --- |
| Linux root 维护账号（生产推荐） | `INGRESS_FILE_OWNER=636:636`、`APISIX_GROUP_ADD=636` | `0600` |
| Linux 非 root 开发 / CI | `INGRESS_FILE_GROUP=<受限可控GID>` + `APISIX_GROUP_ADD=<同GID>` | `0640` |
| macOS（OrbStack / Docker Desktop） | 留空 `INGRESS_FILE_OWNER` 与 `INGRESS_FILE_GROUP`（禁止将 `staff` 20 当私钥组） | `0600` |

> 每次执行 `apisix-ctl.sh` 与 SSH 分发时，必须显式传入与部署一致的属主/属组参数；SSH 发布强制要求设置 `INGRESS_FILE_OWNER` 或 `INGRESS_FILE_GROUP`。

---

## 三、冷启动与新增接入机步骤

1. 在维护机显式指定仓外 `INGRESS_HOME`（如 `/data/apps/ingress`），初始化空路由清单并导入初始证书：
   ```sh
   INGRESS_HOME=/data/apps/ingress INGRESS_FILE_OWNER=636:636 sh ingress/apisix-ctl.sh render --init
   INGRESS_HOME=/data/apps/ingress INGRESS_FILE_OWNER=636:636 sh ingress/apisix-ctl.sh ssl-set main /path/to/cert.pem /path/to/key.pem game.example.com --render-only
   INGRESS_HOME=/data/apps/ingress INGRESS_FILE_OWNER=636:636 sh ingress/apisix-ctl.sh render
   ```
2. 将 `<INGRESS_HOME>/live/` 分发至目标接入机的 `INGRESS_LIVE_DIR`（保证 uid 636 可读且权限为 `0600`/`0640`）。
3. 在接入机通过版本化程序目录与固定状态目录初始化、修改配置并启动 `prod-apisix-<序号>`：
   ```sh
   sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-apisix-1 init
   # 修改 /data/apps/skynet_infra_state/envs/prod-apisix-1.local.env 后核验并启动
   sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-apisix-1 check
   sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-apisix-1 up
   ```
4. 在维护机配置 `<INGRESS_HOME>/state/hosts.list`，执行 `apisix-ctl.sh status` 全量核验通过后再将接入机加入 CLB。

---

## 四、`apisix-ctl.sh` 热更新与重启边界

- **在线热生效（不断开老连接）**：`gate-add`、`gate-move`、`gate-remove`、`ssl-set`、`apply` 均在单机文件锁保护下按序灰度分发至 `hosts.list` 全部接入机（自动 `mtime+1s`、校验 `/_ingress/rev`、Control API `/v1/routes` & `/v1/upstreams` 以及 `openssl s_client` 叶子证书 SHA-256 指纹）；任一台失败自动回滚复验并熔断停止后续分发，未收敛期间禁止叠加任何新变更，修复后执行 `apply` 收敛。
- **需要重启容器的变更**：修改静态配置 [ingress/config.yaml](../ingress/config.yaml)（端口、连接数、worker 数等）仍须逐台摘除 CLB 后重启容器。
- **与游戏侧 Gate 扩缩容协同顺序**：
  - **在线加 Gate**：先在游戏侧拉起新 Gate 并确认 `/healthz = 200`、`gate_ws_listening == 1`、`gate_accepting_games > 0`，再执行 `apisix-ctl.sh gate-add <APP_NAME> <AREA_ID> <GATE_NODE> <私网ip:port>`；
  - **在线迁 Gate**：停旧 Gate、同名新址起服核验后执行 `apisix-ctl.sh gate-move <APP_NAME> <AREA_ID> <GATE_NODE> <旧ip:port> <新ip:port>`；
  - **在线减 Gate**：**必须先执行 `apisix-ctl.sh gate-remove <APP_NAME> <AREA_ID> <GATE_NODE> <当前ip:port>` 并确认全部接入机收敛生效后**，再在游戏侧对目标 Gate 执行 `stop` / `down`。
- **真实客户端 IP 验收**：正式上云前须经真实四层 CLB 发起 `wss://` 登录，核验游戏日志 `[audit]` 中的 `ip` 为玩家真实公网 IP（排除 `docker-proxy`/CNI SNAT 改写且伪造 `X-Forwarded-For` 无效）。

### macOS 单机开发联调（`data,ingress` 同机）

`apisix-ctl.sh gate-add` 仅接受接入机可达的私网字面 IPv4，严格拒绝 `127.0.0.1` 与主机名（如 `host.docker.internal`）。Linux 共享开发机直接填宿主机私网 IP 即可；macOS 单机开发且游戏 `gate` 绑定 `127.0.0.1` 时，可将 APISIX 容器接入对应游戏大区网络并登记 Gate 容器内网 IP：

```sh
docker network connect dev-<APP_SLUG>-<AREA_ID>_default skynet-infra-dev-ingress-apisix-1
GATE_IP=$(docker inspect -f '{{with index .NetworkSettings.Networks "dev-<APP_SLUG>-<AREA_ID>_default"}}{{.IPAddress}}{{end}}' dev-<APP_SLUG>-<AREA_ID>-gate-1)
INGRESS_HOME=<仓外目录> sh ingress/apisix-ctl.sh gate-add <APP_NAME> <AREA_ID> gate "${GATE_IP}:19100"
```

下线游戏大区前先执行 `apisix-ctl.sh gate-remove`，再断开临时网络：

```sh
docker network disconnect dev-<APP_SLUG>-<AREA_ID>_default skynet-infra-dev-ingress-apisix-1
```

> **开发期 IP 变化说明**：持续开发仅修改业务代码（`server/app/`）或配表（`data/`）并原地 `make -C server up` 时，`gate` 镜像未变且容器不重建、IP 不变，APISIX 路由无需改动；若因修改协议/配置重建 `gate`，或执行整区 `dev stop` / `reset-db` 再 `up`，Docker bridge 可能重分配 `gate` 容器 IP 导致 APISIX 返回 `502`，查新 IP 补执行一次 `apisix-ctl.sh gate-move` 即可恢复（Linux 共享机与正式服绑定宿主机固定私网 IP + `PORT_FIX`，无此问题；macOS 单机日常开发仍优先直连 `127.0.0.1:191NN`）。
