# `skynet_infra` 运维仓规范与红线

本仓库是独立的零子模块公共基础设施真源（`data` / `ingress` / `monitoring`），不引入任何 Git Submodule、Skynet 源码或游戏业务逻辑，仅通过稳定运行时契约与下游游戏服务协作。

## 核心红线

- **网络与内部端口边界**：整套环境部署于云内网，入口访问控制交由云安全组白名单统一管理（生产监听端口默认 `0.0.0.0`，支持按需覆写私网/回环 IPv4，包含 `100.64.0.0/10` 云内网段，拒绝公网 IP 与非法格式）。全环境严禁将 `apisix` 内部端口 `9090`/`9091`/`9092`/`9180` 映射到宿主机；带 `skynet.metrics.port` 标签的服务严禁使用 `network_mode: host` 或映射其指标端口。
- **7 层 LB + 无证书 APISIX 约定**：公网域名与 HTTPS/WSS 证书统一由运维 7 层 LB 终结，APISIX 仅在内网提供明文 HTTP/WS `9080` 路由；[ingress/config.yaml](ingress/config.yaml) 静态配置 `real_ip_from: ["0.0.0.0/0"]` + `real_ip_recursive: "off"`，零配置跨云透传真实玩家 IP，且内部探针 `/_ingress/rev` 经 `realip_remote_addr == 127.0.0.1` 锁定仅容器回环可达；`INGRESS_HOME` 与 `INGRESS_LIVE_DIR` 必须为仓外绝对路径，防止运行态配置进入 Git。
- **统一环境变量凭证**：全环境统一通过环境变量（运维发布工具进程注入或本机 `0600` `*.local.env`）注入凭证，不再维护 `secrets/` 文件目录：数据库组（`stacks/data.yaml`）经 Docker Compose `secrets: environment:` 挂载至容器内 `/run/secrets/*`（`docker inspect` 不漏明文），Grafana 管理员密码经容器环境变量 `GF_SECURITY_ADMIN_PASSWORD` 注入；`dev init` 按组生成 `MONGO_PASSWORD`/`REDIS_PASSWORD` 和 Grafana 初始管理员密码（绝不生成游戏 `AUTH_SECRET`/`ADMIN_SECRET`），公共管理员凭证留在状态目录，不再自动导出 root.env。每区独立本地游戏仓，`dev grant` 仅向对应区交付单份 `0600` `grants/<APP_NAME>_<AREA_ID>.env`。
- **单清单与开发组归属保护**：`run.sh` 单清单入口除纯本地只读命令（`config`/`version`）外默认一律对 Compose 项目名强制执行 `working_dir` 归属校验（Docker 查询失败即 fail-closed 拒绝），且对全部建容器命令（`up`/`create`/`run`）强制先执行完整配置与端口红线预检。
- **生产监控必填项**：`envs/prod-monitor-agent.env` 必须显式配置 `PROMETHEUS_REMOTE_WRITE_URL`、`LOKI_PUSH_URL` 与 `ALLOY_HOST_INSTANCE`（绝不默认回退 `127.0.0.1`）；`envs/prod-monitor-center.env` 必须显式配置 `GRAFANA_ADMIN_PASSWORD` 与仓外真实存在的 `ALERTMANAGER_CONFIG_FILE`（禁止指向仓内默认 `receiver: "null"` 配置）。
- **`INFRA_ROOT` 挂载**：Compose 文件中全部程序侧只读挂载必须使用 `${INFRA_ROOT:?}` 绝对路径，确保配合可选 `--project-dir` 状态目录运行时挂载源始终指向当前程序目录。
- **严禁擅自升级已部署版本**：线上与共享开发机运行中的 `skynet_infra` 版本由用户/运维主动决定升级时机，未经明确要求 Agent 不得擅自拉取或切换已部署版本。
- **集群机器角色安装边界（防误装整套设施）**：监控中心机（全环境 1 台）装 `prod-monitor-center` + 本机 `prod-monitor-agent`；APISIX 接入机（2～3 台）装 `prod-apisix-<序号>` + 本机 `prod-monitor-agent`；游戏业务机（按需多台）**仅装 `prod-monitor-agent`**（严禁安装中心监控、APISIX 或公共数据库）；云数据库不装任何 `skynet_infra` 组件，自建独立数据库宿主机仅装 `prod-monitor-agent`。

## 验收门禁

任何改动提交前须通过完整日常门禁（零外部仓依赖）：

```sh
make check
```

涉及 APISIX 接入、公共数据/监控容器编排或跨仓契约变更时，同步针对 `skynet_game` 运行 `make test-ingress`（必填 `SKYNET_GAME_DIR`、`GATE_IMAGE`、`GAME_IMAGE`、`CENTER_IMAGE`）与 `make test-shared-dev`（必填 `SKYNET_GAME_DIR`），具体调用示例见 [README.md](README.md)。
