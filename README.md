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

| 已有环境 | `dev init --groups`（或 `dev.local.env` 中 `INFRA_GROUPS`） | 说明 |
| --- | --- | --- |
| 空机器全套共享开发 | `data,ingress,monitor` | 启动全部三组公共设施 |
| 单机直连开发 | `data`（默认） | 仅启 MongoDB + Redis，客户端直连本机 Gate 完整路径 |
| 已有 MongoDB / Redis | `ingress,monitor` | 游戏直接连接已有数据服务 |
| 已有数据与监控 | `ingress` | 仅补 APISIX 公共接入 |

### 给两个游戏、三个大区接入同一套开发设施

大区由 `APP_NAME` 和 `AREA_ID` 共同确定。同一个游戏的两个区检出同一项目的相同提交，各自有完整的工作目录和本地配置。不要复制已初始化的目录或在同一目录改区号。不同游戏可以复用区号。

| 本地游戏仓 | 项目标识 | 大区 | MongoDB 库 / Redis 键前缀 | Compose 项目 |
| --- | --- | --- | --- | --- |
| `aurora_1` | `aurora` | 1 | `aurora_1` / `aurora_1:*` | `dev-aurora-1` |
| `aurora_2` | `aurora` | 2 | `aurora_2` / `aurora_2:*` | `dev-aurora-2` |
| `tide_1` | `tide` | 1 | `tide_1` / `tide_1:*` | `dev-tide-1` |

**公共机管理员**负责状态目录、数据管理员密码、路由和 Grafana。以下示例从本仓根目录执行。状态目录用仓外绝对路径，后续命令始终使用同一目录。已运行公共组时沿用原状态目录，直接从签发开始。

```sh
export INFRA_PROJECT_DIR="$HOME/skynet-dev"
sh run.sh dev init --groups data,ingress,monitor
# 先核对 envs/*.local.env，尤其是下文的 Linux 监听地址与宿主机端口
sh run.sh dev check && sh run.sh dev up
sh run.sh dev status
sh run.sh dev grant aurora 1
sh run.sh dev grant aurora 2
sh run.sh dev grant tide 1
```

- **监听地址与连接地址解耦（`DATA_BIND_HOST` vs `DATA_ADVERTISE_HOST`）**：`dev grant` 按如下顺序确定写入 `grants/*.env` 的连接地址：① 显式配置了 `DATA_ADVERTISE_HOST` → 优先采用；② `DATA_BIND_HOST` 绑定具体私网/网桥 IP → 自动采用该 IP；③ macOS 单机绑定 `127.0.0.1` 或 `0.0.0.0` → 自动写入 `host.docker.internal`；④ Linux 绑定 `0.0.0.0`（推荐配合云安全组）但未配 `DATA_ADVERTISE_HOST` → 允许签发、不写入假地址，并提示补齐连接地址；⑤ Linux 绑定 `127.0.0.1` 且未配通告地址 → 提示普通网桥容器不可达并留空地址。若端口冲突，在同一文件改 `MONGO_PUBLISH_PORT` 和 `REDIS_PUBLISH_PORT`。
- `dev init` 为新环境生成数据库密码与 Grafana 初始管理员密码。已有配置保留。Grafana 账号默认 `admin`，初始密码见 `envs/monitor.local.env`。已有卷改密码请在 Grafana 中执行并同步保管，重写配置不会改已创建的账号。
- 只交付对应区的 `grants/<APP_NAME>_<AREA_ID>.env`，通过受控通道分发，权限 `0600`。不要共享状态目录、`data.local.env`、旧版 `root.env` 或 Grafana 管理员密码。新版不再生成 `root.env`。旧项目应先签发分区账号，停区后迁移连接配置并保留原游戏密钥。
- `dev grant` 只在命令成功后发布文件。重复执行复用密码并同步本区权限，失败后保留 `.pending` 以便重试。丢失原凭证时先从备份恢复，禁止通过重签轮换线上密码。备份状态目录和数据卷时要配套保存。
- 业务账号为 `app_<APP_NAME>_<AREA_ID>`。MongoDB 在 `admin` 认证，仅授本库 `readWrite` 和 `dbAdmin`。Redis 仅授权本区键读写，ACL 同步持久化到数据卷。开发清库依赖 `SCAN`，共享 Redis 仍可能列出其他区的键名，不能读取或修改其值。键名避免敏感信息。需要隐藏键名或隔离资源占用时使用独立实例。

**游戏开发者**在对应区的独立仓库中执行。下面以 2 区为例，`server/deploy/project.env` 应为 `APP_NAME=aurora`。跨机把路径替换为安全交付的本地文件。

```sh
make -C server dev-init INFRA_ENV="$HOME/skynet-dev/grants/aurora_2.env"
make -C server up
make -C server port
```

`AUTH_SECRET` 和 `ADMIN_SECRET` 由游戏仓独立生成。授权文件不指定 Gate 监听地址。跨机接入在首次启动前自行将游戏仓 `server/deploy/envs/dev.local.env` 的 `GATE_WS_BIND_HOST` 设为游戏机私网地址。单机默认仅回环，先直连 `ws://127.0.0.1:191NN/g/aurora/area_2/ws` 验证，端口以 `make -C server port` 为准。

**接入和运维**由公共机管理员在本仓执行。单机联调在游戏就绪后执行 `sh run.sh dev ingress local-add aurora 2`，查看 `sh run.sh dev ingress status`，通过 `ws://127.0.0.1:9080/g/aurora/area_2/ws` 验证。下线前先 `sh run.sh dev ingress local-remove aurora 2`，再在目标仓 `make -C server down`。跨机使用 [私网 Gate 登记流程](docs/ingress.md)。

Grafana 游戏总览可使用 `/d/skynet-game-overview?var-app=aurora&var-area=2`。用 `up{job="skynet",app="aurora",area="2"}` 核对三个节点均为 1，用 `{app="aurora",area="2"}` 核对 Loki 日志。标签用于筛选，数据源仍然共享，详见 [监控访问边界](docs/monitoring.md)。

### 公共组件凭证归属与全环境传递模型

> 全环境统一通过环境变量 + Compose `secrets: environment:` 传递凭证（无 `secrets/` 文件目录，`docker inspect` 不暴露数据库密码）；`grants/*.env` 仅作为开发环境的便捷交付方式，正式环境不依赖它，全部由运维发布平台直接注入进程环境变量。

| 凭证 | 归属 | 开发环境 | 正式环境 |
| --- | --- | --- | --- |
| **MongoDB 管理员（`root`）** | `skynet_infra` 运维 | `dev init` 生成（留存在状态目录 `envs/data.local.env`） | 云数据库 / 运维管理 |
| **Redis 管理员（`default`）** | `skynet_infra` 运维 | `dev init` 生成（留存在状态目录 `envs/data.local.env`） | 云数据库 / 运维管理 |
| **MongoDB / Redis 业务账号** | 项目 + 大区 | `dev grant <APP_NAME> <AREA_ID>` 签发（单份 `0600` 文件） | 运维发布平台注入环境变量 |
| **`AUTH_SECRET`** | 游戏大区自身 | 游戏仓 `make -C server dev-init` 独立生成 | 运维发布平台注入环境变量 |
| **`ADMIN_SECRET`** | 游戏大区自身 | 游戏仓 `make -C server dev-init` 独立生成 | 运维发布平台注入环境变量 |
| **Grafana 管理员（`admin`）** | `skynet_infra` 运维 | `dev init` 生成（留存在状态目录 `envs/monitor.local.env`） | 运维发布平台注入环境变量 |

> **7 层 LB 与接入约定**：公网域名与 TLS/WSS 由运维 7 层 LB 终结并转发至内网 APISIX `9080`（默认绑定 `0.0.0.0` 交云安全组仅放行 LB），建议运维将 7 层 LB 长连接空闲超时设为 **≥ 90～120 秒**（配合客户端 `PingReq` 心跳间隔 **≤ 25 秒**，详见 [docs/ingress.md](docs/ingress.md)）。

> 数据组已有凭证时重复初始化会保留原值。检测到历史 `skynet-infra-dev-data` 容器或卷但凭证缺失、Docker 不可用或存在空密码行时一律拒绝生成，避免破坏已有数据库认证。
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

# 跨仓端到端联调。先在没有 skynet-infra-dev-* 容器和卷的测试机上执行。
# 默认允许缺失时构建底座，OFFLINE=1 需提前导入对应版本 runtime 等镜像。
make -C /path/to/skynet_game/server IMAGE_TAG=infra-e2e build
SKYNET_GAME_DIR=/path/to/skynet_game \
  GATE_IMAGE=skynet-game-gate:infra-e2e \
  GAME_IMAGE=skynet-game-game:infra-e2e \
  CENTER_IMAGE=skynet-game-center:infra-e2e \
  make test-ingress
SKYNET_GAME_DIR=/path/to/skynet_game make test-shared-dev
```
