# `skynet_infra` 公共基础设施仓库

`skynet_infra` 是零子模块、独立版本化的全环境公共基础设施与监控唯一真源，仅通过稳定的运行时契约（MongoDB / Redis、WebSocket 路径 `/g/<APP_NAME>/area_<AREA_ID>/ws`、`/metrics` 与容器标签）与游戏服务端仓库解耦交互。

> **四仓职责导航**：
> - **`skynet_base`**：跨项目通用 Skynet + Lua 5.5 运行时底座（只读 Submodule，由 `skynet_game` 挂载）
> - **`skynet_game`**：纯游戏服务端引擎框架（只读 Submodule，由各游戏仓挂载于 `server/skynet_game/`）
> - **`skynet_app`**：下游游戏业务仓官方起手模板仓（新建游戏项目唯一官方入口，支持 GitHub / GitLab / Gitea 或纯 Git 创建）
> - **`skynet_infra`（本仓）**：全环境公共数据库、APISIX 接入层、三层监控栈与集群机器角色部署唯一真源

## 一、目录与清单导航

| 组件 / 路径 | 职责 | Compose 项目名 |
| --- | --- | --- |
| [envs/data.env](envs/data.env) · [stacks/data.yaml](stacks/data.yaml) | 开发数据组：MongoDB 8.0（初始化账号 `root`）+ Redis 7.2（环境变量 `MONGO_PASSWORD`/`REDIS_PASSWORD`） | `skynet-infra-dev-data` |
| [envs/ingress.env](envs/ingress.env) · [stacks/apisix.yaml](stacks/apisix.yaml) | 开发公共接入组：APISIX 3.21.0 Standalone JSON（内网 HTTP/WS `9080`，无证书管理） | `skynet-infra-dev-ingress` |
| [envs/monitor.env](envs/monitor.env) · [stacks/monitor-center.yaml](stacks/monitor-center.yaml) + [stacks/monitor-agent.yaml](stacks/monitor-agent.yaml) | 开发监控组：Prometheus / Alertmanager / Loki / Grafana + 本机 Alloy | `skynet-infra-dev-monitor` |
| [envs/prod-apisix.env](envs/prod-apisix.env) | 正式接入节点（默认 `0.0.0.0:9080`，公网 TLS/域名由运维 7 层 LB 终结） | `skynet-infra-ingress-<APISIX_NODE_NAME>`（由清单自动令 `STACK_ID=APISIX_NODE_NAME`） |
| [envs/prod-monitor-center.env](envs/prod-monitor-center.env) | 正式中心监控栈（默认 `0.0.0.0` 交安全组控白名单，强制 `GRAFANA_ADMIN_PASSWORD` 与外部 `ALERTMANAGER_CONFIG_FILE`） | `skynet-infra-monitor-center` |
| [envs/prod-monitor-agent.env](envs/prod-monitor-agent.env) | 正式宿主机唯一采集端 Alloy（强制远端推送 URL 与 `ALLOY_HOST_INSTANCE`） | `skynet-infra-monitor-agent` |
| [ingress/apisix-ctl.sh](ingress/apisix-ctl.sh) | APISIX 路由灰度维护入口（强制仓外 `INGRESS_HOME`） | — |
| [monitoring/](monitoring/) | 单层监控真源：镜像钉死清单、全部 `host`/`skynet`/`game` 告警规则与单测、4 份 Grafana 看板及离线校验 [monitoring/check.sh](monitoring/check.sh) | — |

专题运维手册：

- [监控栈架构、采集契约与运维指南](docs/monitoring.md)
- [APISIX 公共接入层部署与热更运维指南](docs/ingress.md)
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

## 二、开发环境按需选组与初始化

在固定状态目录（或本仓库目录）初始化并按需选择公共组：

| 已有环境 | `dev init --groups`（或 `dev.local.env` 中 `INFRA_GROUPS`） | 说明 |
| --- | --- | --- |
| 空机器全套共享开发 | `data,ingress,monitor` | 启动全部三组公共设施 |
| 单机直连开发 | `data`（默认） | 仅启 MongoDB + Redis，客户端直连本机 Gate 完整路径 |
| 已有 MongoDB / Redis | `ingress,monitor` | 游戏直接连接已有数据服务 |
| 已有数据与监控 | `ingress` | 仅补 APISIX 公共接入 |

```sh
# 0. 初始化配置与随机数据库凭证（默认 --groups data；自动写入 0600 的 envs/data.local.env）
sh run.sh --project-dir <状态目录> dev init --groups data,ingress,monitor

# 1. 静态预检（严格只读）
sh run.sh --project-dir <状态目录> dev check

# 2. 启动并有界等待健康（data 自动实测认证并写出 grants/root.env；打印下游接入与监控入口）
sh run.sh --project-dir <状态目录> dev up

# 3. 按项目/大区签发最小权限 MongoDB + Redis ACL 账号（输出单份 0600 的 grants/<APP_NAME>_<AREA_ID>.env）
sh run.sh --project-dir <状态目录> dev grant <APP_NAME> <AREA_ID>

# 4. 启用 ingress 时：直接登记游戏大区 Gate（纯内网 9080，无需配置证书）
sh run.sh --project-dir <状态目录> dev ingress gate-add <APP_NAME> <AREA_ID> gate <私网ip:port>

# 5. 查看全部已管理组状态与接入层 status 核验
sh run.sh --project-dir <状态目录> dev status

# 6. 协调游戏依赖后按需显式停止单个组（不动其余组）
sh run.sh --project-dir <状态目录> dev stop monitor
```

### 公共组件账号、环境变量传递与多项目多大区边界

> **一区一仓约定**：多个游戏项目或同一项目的多个物理大区共享本基础设施时，**每个物理大区对应 1 个独立的游戏本地仓库目录**（不在同一本地仓库里反复切换 `AREA_ID`），确保 `dev.local.env`、`PORT_FIX`、凭证、`data/` 配表热载与 `hotfix` 完全隔离。
>
> **全环境统一环境变量传递**：正式/测试环境由运维工具直接向进程注入环境变量（或写入 `0600` 的 `*.local.env`），本机开发由 `dev init`/`dev grant` 输出单份 `0600` 环境变量文件，全环境无 `secrets/` 文件目录；数据库组（`stacks/data.yaml`）经 Docker Compose `secrets: environment:` 挂载为容器内 `/run/secrets/*`（`docker inspect` 不暴露明文密码），Grafana 管理员密码经容器环境变量 `GF_SECURITY_ADMIN_PASSWORD` 注入。
>
> **跨宿主机与 Linux 单机使用 `dev grant` 注意事项**：① Linux 单机请按顺序操作：`dev init` → 将 `envs/data.local.env` 的 `DATA_BIND_HOST` 设为游戏容器可达的宿主机私网或 Docker 网桥 IP（如 `172.17.0.1`；若保持 `127.0.0.1`，普通 Linux 网桥下的游戏容器无法访问宿主机回环端口；且 `DATA_BIND_HOST` 为 `127.0.0.1` 或 `0.0.0.0` 时，Linux `grants/*.env` 均不会写入 `MONGO_HOST`/`REDIS_HOST`）→ `dev up` 使端口绑定生效后再执行 `dev grant` → 下游执行 `dev-init`（已有 `dev.local.env` 时手工同步连接地址）；② 多机共享开发时 `grants/*.env` 会把公共机 `DATA_BIND_HOST` 写入 `GATE_WS_BIND_HOST`，在独立游戏开发机使用该文件初始化后须将 `GATE_WS_BIND_HOST` 改为游戏机自身监听地址（或 `127.0.0.1`）。

| 公共组件 | 账号与凭证归属 | 与下游游戏项目连接方式 |
| --- | --- | --- |
| **MongoDB 8.0** | 运维超级账号 `root`（`envs/data.local.env` 的 `MONGO_PASSWORD`）；业务按大区经 `dev grant <APP_NAME> <AREA_ID>` 签发独立最小权限账号 `app_<APP_NAME>_<AREA_ID>`（`authdb=admin`，仅限 `<APP_NAME>_<AREA_ID>` 库 `dbOwner`） | `dev grant` 生成单份 `<状态目录>/grants/<APP_NAME>_<AREA_ID>.env`（`0600`）；游戏仓执行 `make -C server dev-init INFRA_ENV=<该文件>` 一键回填 `dev.local.env` |
| **Redis 7.2** | 运维账号 `default`（`envs/data.local.env` 的 `REDIS_PASSWORD`）；业务按大区经 `dev grant` 签发持久化 ACL 账号 `app_<APP_NAME>_<AREA_ID>`（`/data/users.acl`，仅限 `~<APP_NAME>_<AREA_ID>:*` 键前缀并禁 `FLUSHALL` 等危险命令） | 同上，由 `grants/<APP_NAME>_<AREA_ID>.env` 自动带入 `REDIS_USERNAME` 与独立 `REDIS_PASSWORD`（单人极简开发可直接传 `INFRA_ENV=<状态目录>/grants/root.env`） |
| **游戏自身密钥** | `AUTH_SECRET` / `ADMIN_SECRET` 归属**每个游戏大区自身**（正式由外部 GM 平台下发并由运维注入环境变量），`skynet_infra` 绝不生成或保存 | 本机开发由游戏仓 `make -C server dev-init` 为每个大区仓库独立生成并写入 `0600` `dev.local.env`，跨区/跨项目 Admin 签名自动互拒 |
| **APISIX 接入层** | 公网域名与 TLS/WSS 由运维 7 层 LB 终结；APISIX 仅在内网监听 `9080` 并由 `INGRESS_HOME` 仓外托管路由名单 | 开发环境统一经 `sh run.sh [--project-dir ...] dev ingress ...` 操作，通过精确路径 `/g/<APP_NAME>/area_<AREA_ID>/ws` 路由到对应大区 Gate |
| **监控栈（Grafana）** | 管理员账号 `admin`，密码见 `GRAFANA_ADMIN_PASSWORD` | 业务容器无需任何主动配置，Alloy 自动按 `skynet.node=<APP_NAME>-<AREA_ID>-<NODE_NAME>` 提取 `app`/`area` 标签；Grafana 看板顶部通过 `$app`、`$area` 下拉隔离查看各项目与各大区的指标和日志 |

> `dev init` 采用 fail-closed 状态机：已存在凭证时幂等保留；检测到历史 `skynet-infra-dev-data` 容器或卷但凭证缺失、Docker 不可用或存在空密码行时一律拒绝生成，避免破坏已有数据库认证。
>
> **停服顺序纪律**：停公共数据组优先使用 `sh run.sh dev stop data`（保留容器与数据卷，**不自动拦截运行中的游戏容器**），**切勿在依赖它的游戏节点未停止前停止数据组**——游戏 `game`/`center` 容器设置了 `stop_grace_period: 8760h` 存盘保档机制，MongoDB 不可达时会一直等待存盘排空而不强杀。

---

## 三、正式环境部署与升级

部署目录布局与交付方式由运维自行决定；`run.sh` 始终从自身所在程序目录读取基础清单、Compose、规则与看板，可选通过 `--project-dir <状态目录>` 将本机配置独立存放；**所有生产角色均支持运维发布平台直接注入环境变量运行（无需创建 `*.local.env`），也支持通过 `init` 生成本地文件**。

> 若采用压缩包方式升级，请解压到干净目录而非覆盖旧目录，避免已删除的旧告警规则或看板文件残留。

- **监控中心机**（全环境 1 台，默认监听 `0.0.0.0` 交安全组控制）：
  ```sh
  sh run.sh --project-dir <状态目录> prod-monitor-center init
  # 修改 <状态目录>/envs/prod-monitor-center.local.env 与 alertmanager.yml（或直接注入环境变量）
  sh run.sh --project-dir <状态目录> prod-monitor-center check
  sh run.sh --project-dir <状态目录> prod-monitor-center up
  ```
- **APISIX 接入机**（全环境 2～3 台，默认监听 `0.0.0.0:9080` 交安全组仅放行 7 层 LB）：
  ```sh
  sh run.sh --project-dir <状态目录> prod-apisix-1 init
  # 核对 APISIX_NODE_NAME 与仓外 INGRESS_LIVE_DIR（或直接注入环境变量）
  sh run.sh --project-dir <状态目录> prod-apisix-1 check
  sh run.sh --project-dir <状态目录> prod-apisix-1 up
  ```
- **游戏业务机 / 自建数据库机 / 共享开发新增游戏机**（每台跑 Docker 的宿主机各 1 个，**仅装采集器**）：
  ```sh
  sh run.sh --project-dir <状态目录> prod-monitor-agent init
  # 填写 PROMETHEUS_REMOTE_WRITE_URL、LOKI_PUSH_URL 与唯一 ALLOY_HOST_INSTANCE
  sh run.sh --project-dir <状态目录> prod-monitor-agent check
  sh run.sh --project-dir <状态目录> prod-monitor-agent up
  ```

---

## 四、离线镜像导出与门禁验证

```sh
# 日常离线门禁（零外部仓库依赖；私有镜像仓库可统一传 IMAGE_PREFIX=harbor.internal/infra/）
make check

# 离线镜像打包（可选 EXPORT_PLATFORM=linux/amd64 与 IMAGE_PREFIX=harbor.internal/infra/；目标机执行 docker load -i <归档>）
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
