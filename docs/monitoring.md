# 监控栈架构、采集契约与运维指南

本手册说明 `skynet_infra` 托管的三层可观测性栈架构、开发与正式部署方式、游戏/底座运行期暴露契约、日志分级保留策略及不同宿主机平台的差异。

## 共享监控的访问边界

一个大区的日常入口使用 `/d/skynet-game-overview?var-app=aurora&var-area=2`，同时选择项目和大区。跨游戏看板导航保留变量，主机资源与全局告警管理仍属于公共运维。设置静默时同时限定 `app`、`area` 和目标节点，避免同区号的另一个游戏被静默。

Alloy 按标签分流，Grafana 变量仅过滤显示。能查询共享数据源的用户可以切换范围。仅向受信任的跨区运维开放共享 Grafana、Prometheus、Loki 和 Docker 访问权限。要求不同团队互不可见时，应使用独立数据源并在服务端限制访问，不能只分配不同看板链接。

## 一、三层观测视图与文件布局

| 层次 | 关注内容 | 规则与看板（均位于 [monitoring/](../monitoring/)） |
| --- | --- | --- |
| 机器 / Docker | 主机 CPU、内存、磁盘空间/IO、网络；容器 CPU、内存（对比上限）、文件系统、网络、重启次数、日志行数/秒及 Alloy 自身存活 | `prometheus/rules/host.yml` · `grafana/dashboards/host-containers.json` |
| Skynet 运行时 | 服务存活（`skynet_service_up`）、单服务 CPU Top、消息/秒、队列积压（`mqlen`）、协程数（`tasks`）、Lua 内存、进程 RSS、命令量/错误/耗时 | `prometheus/rules/skynet.yml` · `grafana/dashboards/overview.json` · `skynet-node.json` |
| 游戏业务与接入层 | 在线人数、活跃 WS、登录量、玩家请求 p50/p95/p99 延迟与错误、存盘队列/确定性写失败与告警统计；`game.yml` 另含 Gate WS 监听告警；APISIX `9092` 指标由 Alloy 采集进 Prometheus 供按需查询与存活告警 | `prometheus/rules/game.yml` · `grafana/dashboards/game-overview.json` |

---

## 二、部署角色与环境清单

监控栈拆分为两份独立 Compose 积木，均经 [run.sh](../run.sh) 统一导出 `INFRA_ROOT` 并自动加载 [monitoring/images.env](../monitoring/images.env)：

- **中心端（[stacks/monitor-center.yaml](../stacks/monitor-center.yaml)）**：全局一套 Prometheus、Alertmanager、Loki、Grafana。
  - 日常运维统一访问 Grafana 一个 Web 入口（默认首页 `/d/skynet-overview`，顶部导航串联全部 `skynet` 标签看板、全局告警规则和静默管理，日志在看板内查看；Loki 为纯 HTTP API，探活使用 `/ready`）。
  - Prometheus 开启 `--web.enable-remote-write-receiver` 仅接收各宿主机 Alloy 推送、不主动抓目标（未启用 `--web.enable-lifecycle`，重载请发 `SIGHUP`），并设时间与体积双上限防写满磁盘。
  - **开发环境（[envs/monitor.env](../envs/monitor.env)）**：合并启动中心端与本机 Alloy，单机允许默认 `CENTER_BIND_HOST=127.0.0.1` 与仓内默认 `monitoring/alertmanager/alertmanager.yml`（`receiver: "null"`）。
  - **正式环境（[envs/prod-monitor-center.env](../envs/prod-monitor-center.env)）**：端口默认绑定 `0.0.0.0`（访问控制交云安全组白名单，可按需通过 `CENTER_BIND_HOST` 覆写），强制配置 `GRAFANA_ADMIN_PASSWORD` 与仓外真实存在的 `ALERTMANAGER_CONFIG_FILE`（必须配置飞书/钉钉/企微/邮件等真实接收器，严禁指向仓内默认 `null` 配置；升级程序目录时外部告警配置不受影响）。
- **采集端（[stacks/monitor-agent.yaml](../stacks/monitor-agent.yaml)）**：每台跑 Docker 的宿主机（游戏机、数据库机、接入机及监控中心机自身）部署唯一一个 Grafana Alloy 容器。
  - 采用 `network_mode: host`、`pid: host` 与 `cgroup: host`（确保 Linux cgroup v2 宿主机内置 cAdvisor 可读取同机容器指标），只读挂载 `/`、`/proc`、`/sys`、`${DOCKER_DATA_ROOT:-/var/lib/docker}` 与 `${DOCKER_SOCK:-/var/run/docker.sock}`（加具名卷保存 `remote_write` WAL 与日志读取位点；若宿主机将 Docker `data-root` 迁至数据盘或自定义 socket，通过 `DOCKER_DATA_ROOT` / `DOCKER_SOCK` 覆盖即可），自身 HTTP 仅监听 `127.0.0.1`。
  - **正式环境（[envs/prod-monitor-agent.env](../envs/prod-monitor-agent.env)）**：强制 `PROMETHEUS_REMOTE_WRITE_URL`、`LOKI_PUSH_URL` 与 `ALLOY_HOST_INSTANCE`，绝不回退 `127.0.0.1`。

> **安全边界与私仓镜像**：挂载 `${DOCKER_SOCK:-/var/run/docker.sock}` 权限等价宿主机 root，Alloy 按可信基础设施管理——全部 5 个监控镜像版本在 `monitoring/images.env` 钉死（不可被同名环境变量覆写），如需切内网镜像私仓统一设置 `IMAGE_PREFIX`（非空须以 `/` 结尾，如 `harbor.internal/infra/`），除上述只读挂载与自身状态卷外不增加额外宿主机挂载。

---

## 三、外部节点接入契约与日志保留

### 1. 容器标签自动发现 `/metrics`

被监控容器无需在 Prometheus 维护静态目标列表，仅需声明 Docker 标签：

- `skynet.metrics.port`（必填）：节点内部 HTTP admin / 指标端口（例如游戏 `gate=19201`、`game=19202`、`center=19203`、`apisix=9092`）；
- `skynet.metrics.path`（可选）：抓取路径，缺省 `/metrics`（`apisix` 为 `/apisix/prometheus/metrics`）；
- `skynet.node`（可选）：节点名（游戏统一为 `<APP_NAME>-<AREA_ID>-<NODE_NAME>`）。

Alloy 抓取时附加 `job="skynet"`、`instance="<host>/<node>"`、`host`、`node`、`container` 标签，并自动从 `<APP_NAME>-<AREA_ID>-<NODE_NAME>` 格式的 `skynet.node` 中解析出低基数 `app` 与 `area` 标签（同步作用于 Prometheus 指标、告警路由与 Loki 日志流）；严禁带 `skynet.metrics.port` 的容器使用 `network_mode: host` 或将该端口映射到宿主机。在 Grafana 的「监控总览」「游戏总览」「Skynet 节点」看板顶部均可通过 `$app`、`$area` 下拉筛选单项目/单大区指标（其中「游戏总览」同步按 `$app`/`$area` 过滤告警计数与 Loki 日志，「监控总览」的告警计数和列表也遵循所选项目与大区，选择全部时可见公共告警）；正式环境 Alertmanager 亦可通过 `matchers: [app="<APP_NAME>"]` 将告警路由至对应项目组群。`TargetDown` 覆盖运行中容器 `/metrics` 不可达，`TargetMissing` 覆盖容器停止或退出后从 Docker 发现消失（由 `CollectorDown` 按 `host` 抑制同主机误报；主动永久下线或改名节点时请在 Alertmanager/Grafana 为对应 `instance` 添加 24 小时静默）。

### 2. 日志流与分级保留（7 天 / 90 天）

- **stdout 与多行堆栈合并**：业务容器不自建日志文件，统一经 stdout 输出，由 Docker `json-file` 轮转；Alloy 对带 `skynet.metrics.port` 的容器启用 `stage.multiline` 折叠多行 Lua `stack traceback`，对 `loki.write` 配置无限退避重试（`max_backoff_retries = 0`）并配 `AlloyLogPushRetrying` 与 `AlloyLogEntriesDropped` 告警防静默丢日志。
- **有界标签**：仅提取 `instance`（宿主机标识）、`app`、`area`（仅标准游戏容器从 `skynet.node` 解析）、`container`、`compose_service` 与三值 `kind`（`audit` / `alert` / `log`，按行首 `[audit]` / `[alert]` 分类），严禁高基数标签。
- **分级保留**：Loki 普通日志保留 **7 天**（`168h`），审计日志 `{kind="audit"}` 经 `retention_stream` 单独保留 **90 天**（`2160h`）。

---

## 四、宿主机约定与平台差异

- **宿主机 `/etc/docker/daemon.json`**：生产宿主机统一配置默认日志轮转（总容量须覆盖 Loki 可能中断的最长恢复窗口）与私网地址池：
  ```json
  {
    "log-driver": "json-file",
    "log-opts": {
      "max-size": "50m",
      "max-file": "5"
    }
  }
  ```
- **资源边界**：所有监控组件与业务容器应配置 `mem_limit`（否则 `ContainerMemoryNearLimit` 不生效）；状态数据统一使用具名卷。
- **Linux 宿主机**：全部能力原生生效，Alloy 以 `network_mode: host` 直接通过容器桥接内网 IP 抓取同机节点。
- **macOS（OrbStack / Docker Desktop）**：宿主机指标反映的是 Linux 虚拟机而非 macOS 物理硬件；在 OrbStack 下 `network_mode: host` 可直达容器桥接 IP，若部分 Docker Desktop 网络模式下不可达，可按需调整本地采集网络。
