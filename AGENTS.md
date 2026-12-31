# `skynet_infra` 运维仓规范与红线

本仓库是独立的零子模块公共基础设施真源（`data` / `ingress` / `monitoring`），不引入任何 Git Submodule、Skynet 源码或游戏业务逻辑，仅通过稳定运行时契约与下游游戏服务协作。

## 核心红线

- **网络与端口绑定**：全部对外映射端口（`apisix:9443`、`mongo:27017`、`redis:6379`、`prometheus:9090`、`alertmanager:9093`、`loki:3100`、`grafana:3000`）必须显式绑定私网或回环 IPv4（`127/8`、`10/8`、`172.16-31/12`、`192.168/16`），严禁绑定 `0.0.0.0`、公网 IP 或通配 IPv6；全环境严禁映射 `apisix` 内部端口 `9090`/`9091`/`9092`/`9180`，正式环境严禁映射明文 `9080`；带 `skynet.metrics.port` 标签的服务严禁使用 `network_mode: host` 或映射其指标端口。
- **私钥权限与仓外隔离**：APISIX `live/apisix.json` 严格执行 `0600`/`0640`（无 `0644` 兜底）；`INGRESS_HOME` 与 `INGRESS_LIVE_DIR` 强制使用绝对路径，`ingress/apisix-ctl.sh` 与 `run.sh` 强制拒绝 `INGRESS_HOME`、`certs/`、`state/`、`live/`、`--out-dir`、`INGRESS_LIVE_DIR` 或 `hosts.list` 本地 `live` 目录（含符号链接目标）落在程序仓库目录内，防止私钥误入 Git。
- **单清单与开发组归属保护**：`run.sh` 单清单入口除纯本地只读命令（`config`/`version`）外默认一律对 Compose 项目名强制执行 `working_dir` 归属校验（Docker 查询失败即 fail-closed 拒绝），且对全部建容器命令（`up`/`create`/`run`）强制先执行完整配置与端口红线预检，防止跨目录误接管或借 `create` + `start` 绕过校验。
- **生产监控必填项**：`envs/prod-monitor-agent.env` 必须显式配置 `PROMETHEUS_REMOTE_WRITE_URL`、`LOKI_PUSH_URL` 与 `ALLOY_HOST_INSTANCE`（绝不默认回退 `127.0.0.1`）；`envs/prod-monitor-center.env` 必须显式配置 `CENTER_BIND_HOST`、`GRAFANA_ADMIN_PASSWORD` 与仓外真实存在的 `ALERTMANAGER_CONFIG_FILE`（禁止指向仓内默认 `receiver: "null"` 配置）。
- **`INFRA_ROOT` 挂载与无残留升级**：Compose 文件中全部程序侧只读挂载必须使用 `${INFRA_ROOT:?}` 绝对路径，确保配合外部 `--project-dir` 状态目录与版本化只读程序目录运行时挂载源始终指向当前版本目录；严禁覆盖解压旧版本程序目录。
- **严禁擅自升级已部署版本**：线上与共享开发机运行中的 `skynet_infra-<TAG>` 版本目录由用户/运维主动决定升级时机，未经明确要求 Agent 不得擅自拉取新 Tag 或切换运行中版本目录。
- **`dev init` 与生产角色 `init` fail-closed**：`run.sh dev init` 仅用于开发环境公共组且仅管理 `mongo.password` / `redis.password`（绝不生成游戏 `auth.secret` / `admin.secret`），遇已有容器/数据卷缺失凭证、Docker 不可用、空文件或 MongoDB 8.0（UID 999）不可读一律失败退出；3 个生产角色清单（`prod-monitor-center`、`prod-monitor-agent`、`prod-apisix[-<序号>]`）统一通过 `run.sh <角色> init → 修改 local.env → check → up` 幂等初始化（原子无覆盖、保留已有文件、拒绝符号链接/非普通文件），开发组调用单清单 `init` 一律拒绝并引导改用 `dev init`。
- **集群机器角色安装边界（防误装整套设施）**：监控中心机（全环境 1 台）装 `prod-monitor-center` + 本机 `prod-monitor-agent`；APISIX 接入机（2～3 台）装 `prod-apisix-<序号>` + 本机 `prod-monitor-agent`；游戏业务机（按需多台）**仅装 `prod-monitor-agent`**（严禁安装中心监控、APISIX 或公共数据库）；云数据库不装任何 `skynet_infra` 组件，自建独立数据库宿主机仅装 `prod-monitor-agent`；多机共享开发/测试环境仅主公共机运行 `dev init --groups data,ingress,monitor`，其余新增开发游戏机只需运行 `prod-monitor-agent init/check/up` 指向主公共机。

## 验收门禁

任何改动提交前须通过完整日常门禁（零外部仓依赖）：

```sh
make check
```

涉及 APISIX 接入、公共数据/监控容器编排或跨仓契约变更时，同步针对 `skynet_game` 运行 `make test-ingress` 与 `make test-shared-dev`。
