# Changelog

## v0.1.1

- **离线导出可靠化**：提取独立脚本 `tools/export_images.sh` 供 `export-data` / `export-ingress` / `export-monitoring` 共用，修复 `export-monitoring` 嵌套单引号语法错误，改为先 `docker save -o` 写临时 tar 再压缩并原子替换（杜绝管道吞掉 `docker save` 非零退出码，清单同步原子替换）。
- **单清单归属保护（fail-closed）**：将 Compose 项目 `working_dir` 归属校验下沉至 `run.sh` 单清单公共入口，覆盖 `check` / `up` / `stop` / `down` / `create` / `start` / `restart` / `rm` / `kill`，且 Docker 查询失败直接拒绝继续。
- **私钥仓外守卫补齐符号链接检查**：`apisix_ctl.py` 在 `certs/` / `state/` / `live/`、`ssl-set` 写入与权限修改前及 `atomic_write_text` 统一执行 `reject_repo_path()`，拦截通过符号链接将证书私钥写入程序仓库目录。
- **监控镜像防宿主机覆写与路径一致性**：`run.sh`、`monitoring/check.sh`、`tools/export_images.sh` 与 `Makefile` 渲染/导出监控栈前清理宿主机 5 个监控镜像环境变量以保证 `monitoring/images.env` 钉死版本；`run.sh` 与 `apisix_ctl.py` 统一强制 `INGRESS_HOME`（及 `prod-apisix` 的 `INGRESS_LIVE_DIR`）为绝对路径。

## v0.1.0

- 独立拆仓建库，成为全环境公共基础设施唯一真源（零子模块、零 `project.env`、零 Compose `include` 转发层）。
- 收口单层 `monitoring/` 真源：合并 `host` / `skynet` / `game` 全部 Prometheus 告警规则与单测、4 份 Grafana 看板、Alertmanager/Loki/Alloy 配置及经 `run.sh` 渲染校验挂载归属的 `monitoring/check.sh`。
- 提供 6 份标准清单（开发 `data` / `ingress` / `monitor` 与正式 `prod-apisix` / `prod-monitor-center` / `prod-monitor-agent`），正式监控清单强制远端推送地址与外部 `ALERTMANAGER_CONFIG_FILE`。
- 统一 `run.sh` 入口支持版本化只读程序目录 + 固定 `--project-dir` 状态目录无残留升级，保留 `dev init` fail-closed 状态机与 `ingress/apisix-ctl.sh` 仓外私钥路径守卫。
- 提供 `export-data` / `export-ingress` / `export-monitoring` 离线镜像导出与跨仓 `test-ingress` / `test-shared-dev` 联调目标。
