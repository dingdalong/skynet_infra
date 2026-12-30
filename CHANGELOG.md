# Changelog

## v0.1.0

- 独立拆仓建库，成为全环境公共基础设施唯一真源（零子模块、零 `project.env`、零 Compose `include` 转发层）。
- 收口单层 `monitoring/` 真源：合并 `host` / `skynet` / `game` 全部 Prometheus 告警规则与单测、4 份 Grafana 看板、Alertmanager/Loki/Alloy 配置及经 `run.sh` 渲染校验挂载归属的 `monitoring/check.sh`。
- 提供 6 份标准清单（开发 `data` / `ingress` / `monitor` 与正式 `prod-apisix` / `prod-monitor-center` / `prod-monitor-agent`），正式监控清单强制远端推送地址与外部 `ALERTMANAGER_CONFIG_FILE`。
- 统一 `run.sh` 入口支持版本化只读程序目录 + 固定 `--project-dir` 状态目录无残留升级，保留 `dev init` fail-closed 状态机与 `ingress/apisix-ctl.sh` 仓外私钥路径守卫。
- 提供 `export-data` / `export-ingress` / `export-monitoring` 离线镜像导出与跨仓 `test-ingress` / `test-shared-dev` 联调目标。
