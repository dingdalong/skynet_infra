# `skynet_infra` 公共基础设施仓库

`skynet_infra` 是零子模块、独立版本化的全环境公共基础设施与监控唯一真源，仅通过稳定的运行时契约（MongoDB / Redis、WebSocket 路径 `/g/<APP_NAME>/area_<AREA_ID>/ws`、`/metrics` 与容器标签）与游戏服务端仓库解耦交互。

> **四仓职责导航**：
> - **`skynet_base`**：跨项目通用 Skynet + Lua 5.5 运行时底座（只读 Submodule，由 `skynet_game` 挂载）
> - **`skynet_game`**：纯游戏服务端引擎框架（只读 Submodule，由各游戏仓挂载于 `server/skynet_game/`）
> - **`skynet_app`**：下游游戏业务仓唯一官方 GitHub Template（新建游戏项目入口，点击 `Use this template` 开箱起步）
> - **`skynet_infra`（本仓）**：全环境公共数据库、APISIX 接入层、三层监控栈与集群机器角色部署唯一真源

## 一、目录与清单导航

| 组件 / 路径 | 职责 | Compose 项目名 |
| --- | --- | --- |
| [envs/data.env](envs/data.env) · [stacks/data.yaml](stacks/data.yaml) | 开发数据组：MongoDB 8.0（初始化账号 `root`）+ Redis 7.2 | `skynet-infra-dev-data` |
| [envs/ingress.env](envs/ingress.env) · [stacks/apisix.yaml](stacks/apisix.yaml) | 开发公共接入组：APISIX 3.21.0 Standalone JSON | `skynet-infra-dev-ingress` |
| [envs/monitor.env](envs/monitor.env) · [stacks/monitor-center.yaml](stacks/monitor-center.yaml) + [stacks/monitor-agent.yaml](stacks/monitor-agent.yaml) | 开发监控组：Prometheus / Alertmanager / Loki / Grafana + 本机 Alloy | `skynet-infra-dev-monitor` |
| [envs/prod-apisix.env](envs/prod-apisix.env) | 正式接入节点（每台接入机独立 `prod-apisix-<序号>.local.env`） | `skynet-infra-ingress-<STACK_ID>` |
| [envs/prod-monitor-center.env](envs/prod-monitor-center.env) | 正式中心监控栈（强制 `CENTER_BIND_HOST`、`GRAFANA_ADMIN_PASSWORD` 与外部 `ALERTMANAGER_CONFIG_FILE`） | `skynet-infra-monitor-center` |
| [envs/prod-monitor-agent.env](envs/prod-monitor-agent.env) | 正式宿主机唯一采集端 Alloy（强制远端推送 URL 与 `ALLOY_HOST_INSTANCE`） | `skynet-infra-monitor-agent` |
| [ingress/apisix-ctl.sh](ingress/apisix-ctl.sh) | APISIX 路由与证书灰度维护入口（强制仓外 `INGRESS_HOME`） | — |
| [monitoring/](monitoring/) | 单层监控真源：镜像钉死清单、全部 `host`/`skynet`/`game` 告警规则与单测、4 份 Grafana 看板及离线校验 [monitoring/check.sh](monitoring/check.sh) | — |

专题运维手册：

- [监控栈架构、采集契约与运维指南](docs/monitoring.md)
- [APISIX 公共接入层部署、权限与热更运维指南](docs/ingress.md)
- [运维仓红线与协作规范](AGENTS.md)

### 集群机器角色安装矩阵

> 按「**全环境装 1 套**」与「**每台宿主机装 1 个采集器**」严格分工，严禁在游戏业务机上误装中心监控或公共数据库：

| 机器角色 | 数量 | 应安装的 `skynet_infra` 角色 | 不应安装 |
| --- | --- | --- | --- |
| **监控中心机** | 全环境 1 台 | `prod-monitor-center` + 本机 `prod-monitor-agent` | 游戏节点、公共数据库 |
| **APISIX 接入机** | 全环境 2～3 台 | `prod-apisix-<序号>` + 本机 `prod-monitor-agent` | 中心监控、公共数据库 |
| **游戏业务机** | 按需多台 | **仅装 `prod-monitor-agent`**（其余跑游戏三节点） | 中心监控、APISIX、公共数据库 |
| **数据库（MongoDB / Redis）** | 全环境 1 套 | 云数据库不装任何 `skynet_infra` 组件；自建独立数据库宿主机**仅装 `prod-monitor-agent`** | 中心监控、APISIX、游戏节点 |
| **多机共享开发 / 测试环境** | 主公共机 1 台 + 游戏机多台 | 主公共机运行 `dev init --groups data,ingress,monitor`；其余新增开发游戏机**只需运行 `prod-monitor-agent init/check/up`** 指向主公共机 | 新增游戏机不得重复运行 `dev init`/`dev up` 启公共设施 |

---

## 二、开发环境按需选组与安全初始化

在固定状态目录（或本仓库目录）初始化并按需选择公共组：

| 已有环境 | `--groups` / `INFRA_GROUPS` | 说明 |
| --- | --- | --- |
| 空机器全套共享开发 | `data,ingress,monitor` | 启动全部三组公共设施 |
| 单机直连开发 | `data`（默认） | 仅启 MongoDB + Redis，客户端直连本机 Gate 完整路径 |
| 已有 MongoDB / Redis | `ingress,monitor` | 游戏直接连接已有数据服务 |
| 已有数据与监控 | `ingress` | 仅补 APISIX 公共接入 |

```sh
# 0. 显式初始化配置模板与 32 字节数据库凭证（默认 --groups data，支持外部 --project-dir）
sh run.sh dev init
# 全套共享开发示例：
# sh run.sh --project-dir /data/apps/skynet_infra_dev_state dev init --groups data,ingress,monitor

# 1. 静态预检（严格只读，含接入组私钥权限预检）
sh run.sh dev check

# 2. 启动并有界等待健康（data 自动在容器内实测 MongoDB/Redis 认证并打印下游接入参考）
sh run.sh dev up

# 3. 查看全部已管理组状态与接入层 status 核验
sh run.sh dev status

# 4. 协调游戏依赖后按需显式停止单个组（不动其余组）
sh run.sh dev stop monitor
```

> `dev init` 采用 fail-closed 状态机：已存在凭证时幂等保留；检测到历史 `skynet-infra-dev-data` 容器或卷但凭证缺失、Docker 不可用或存在空文件时一律拒绝生成，避免破坏已有数据库认证。
>
> **停服顺序纪律**：停公共数据组优先使用 `sh run.sh dev stop data`（校验 `INFRA_GROUPS` 与状态目录归属且保留容器与数据卷，**不自动拦截运行中的游戏容器**），**切勿在依赖它的游戏节点未停止前执行 `dev stop data` 或 `run.sh data down`**——游戏 `game`/`center` 容器设置了 `stop_grace_period: 8760h` 存盘保档机制，MongoDB 不可达时会一直等待存盘排空而不强杀。

---

## 三、正式环境部署与无残留升级模型

正式机采用**版本化只读程序目录 + 固定 `--project-dir` 状态目录**彻底分层，严禁覆盖解压：

1. **按版本归档交付程序包**：
   ```sh
   # 首次部署可先取最新正式发布 Tag（排除预发布后缀）；升级时显式指定目标 <TAG>
   TAG=$(git tag -l 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
   git archive --format=tar.gz --prefix="skynet_infra-${TAG}/" "$TAG" -o "skynet_infra-${TAG}.tar.gz"
   ```
2. **解压到独立版本目录（升级时解压到新版本目录如 `skynet_infra-<新TAG>/`，绝不覆盖旧目录，彻底杜绝已删规则文件残留）**：
   ```sh
   mkdir -p /data/apps/skynet_infra_state/envs
   tar -xzf skynet_infra-<TAG>.tar.gz -C /data/apps
   ```
3. **按机器角色在固定状态目录执行幂等 `init` 生成本机配置模板，修改后 `check` → `up`**（所有生产角色统一遵循 `init → 修改对应 local.env → check → up`；`run.sh` 始终从 `$INFRA_ROOT` 读取基础清单/Compose/规则/看板，仅从 `--project-dir` 读取 `*.local.env`、`alertmanager.yml` 与密钥，且 Compose `working_dir` 始终稳定指向固定状态目录）：
   - **监控中心机**（全环境 1 台）：`prod-monitor-center init` 会同时在状态目录生成 `envs/prod-monitor-center.local.env`（自动指向 `<状态目录>/alertmanager.yml`）与仓外 `alertmanager.yml` 起点，修改 `CENTER_BIND_HOST`、`GRAFANA_ADMIN_PASSWORD` 并将 `"null"` 接收器替换为真实告警通知渠道；随后按需一并部署本机 `prod-monitor-agent`：
     ```sh
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-monitor-center init
     # 修改 /data/apps/skynet_infra_state/envs/prod-monitor-center.local.env 与 alertmanager.yml
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-monitor-center check
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-monitor-center up
     ```
   - **APISIX 接入机**（全环境 2～3 台）：核对 `APISIX_NODE_NAME`、`APISIX_PROXY_BIND_HOST` 与仓外 `INGRESS_LIVE_DIR`，随后部署本机 `prod-monitor-agent`：
     ```sh
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-apisix-1 init
     # 修改 /data/apps/skynet_infra_state/envs/prod-apisix-1.local.env
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-apisix-1 check
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-apisix-1 up
     ```
   - **游戏业务机 / 自建数据库机 / 共享开发新增游戏机**（每台跑 Docker 的宿主机各 1 个，**仅装采集器**）：填写 `PROMETHEUS_REMOTE_WRITE_URL`、`LOKI_PUSH_URL` 与唯一 `ALLOY_HOST_INSTANCE`：
     ```sh
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-monitor-agent init
     # 修改 /data/apps/skynet_infra_state/envs/prod-monitor-agent.local.env
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-monitor-agent check
     sh /data/apps/skynet_infra-<TAG>/run.sh --project-dir /data/apps/skynet_infra_state prod-monitor-agent up
     ```

---

## 四、离线镜像导出与门禁验证

```sh
# 日常离线门禁（零外部仓库依赖）
make check

# 离线镜像打包（可选 EXPORT_PLATFORM=linux/amd64；目标机执行 docker load -i <归档>）
make export-data
make export-ingress
make export-monitoring

# 跨仓端到端联调（对接 skynet_game 仓库与三节点镜像）
SKYNET_GAME_DIR=/path/to/skynet_game \
  GATE_IMAGE=skynet-game-gate:infra-e2e \
  GAME_IMAGE=skynet-game-game:infra-e2e \
  CENTER_IMAGE=skynet-game-center:infra-e2e \
  make test-ingress
SKYNET_GAME_DIR=/path/to/skynet_game make test-shared-dev
```
