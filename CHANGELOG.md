# Changelog

## v0.3.4

- **APISIX 远端 SSH 发布超时与安全加固**：`ingress/apisix_ctl.py` 统一为所有远端 SSH 读写、原子替换、回滚与探测补充可配置超时上限（`INGRESS_SSH_TIMEOUT_SEC`，默认 `20s`）及 `ServerAliveInterval=5` / `ServerAliveCountMax=3` 保活参数，超时后显式报错「远端执行结果未知」并保留 `deploy.state` 供 `status`/`apply` 收敛（不叠发冲突回滚）；`parse_hosts_list` 拦截以 `-` 开头或含空白的 `host` 参数注入及非法端口（`1..65535`），`_ssh_base_cmd` 增加 `--` 分隔符；远端 `mtime` 等待循环增设上限（`INGRESS_REMOTE_MTIME_WAIT_MAX_SEC`，默认 `5s`），防止目标机时钟漂移导致无限阻塞。
- **离线回归测试补齐**：`tests/apisix_ctl_test.sh` 新增第 11 组 SSH 专项用例，覆盖主机参数注入拦截、非法端口、SSH 挂起超时保留 `deploy.state` 且不重叠回滚以及未来 `mtime` 快速失败守卫。

## v0.3.3

- **取消 `grants/root.env` 与统一最小权限签发**：开发环境不再自动导出 `grants/root.env`，公共管理员密码与随机生成的 Grafana 初始管理员密码统一留在状态目录；`dev grant` 改为加锁 + `.pending` 两阶段发布、对已有账号先验原密码再同步权限，MongoDB 收紧至 `readWrite` + `dbAdmin`、Redis ACL 收紧至白名单命令集，且 `docker exec` 不再通过命令行传密码。
- **区分数据库监听地址与通告连接地址**：新增可选 `DATA_ADVERTISE_HOST`，支持 Linux 共享机保持 `DATA_BIND_HOST=0.0.0.0`（交云安全组）同时为 `dev grant` 指定可达私网连接地址；未配置通告地址时允许签发但留空连接地址并明确告警，不再静默写入不可达地址。
- **单机 APISIX 快捷入口与监控隔离增强**：新增 `dev ingress local-add` / `local-remove`；3 份游戏相关 Grafana 看板开启 `includeVars: true` 保留 `$app`/`$area` 变量并使总览告警面板按项目/大区筛选；日常 `make check` 可与已运行的开发组共存，`tests/shared_dev_e2e_test.sh` 新增跨区数据库读写拒绝、3×3 Admin 签名组合与真实 Grafana/Prometheus/Loki 查询验收。

## v0.3.2

- **监控标签与告警规则修复**：修复 `monitoring/alloy/config.alloy` 4 处 `skynet.node` 正则（`+` → `*`），使长度为 1 的合法 `APP_NAME` 正常提取 `app` / `area` 标签并在 `monitoring/check.sh` 补充回归校验；修复 `monitoring/prometheus/rules/game.yml` 中 `PlayerRequestSlow` 聚合维度，保留 `app`、`area`、`host` 标签以支持按项目与大区告警分流，并同步更新 `monitoring/prometheus/tests/game.test.yml`。
- **运维文档与示例校准**：补充 `docs/ingress.md` 禁映射端口 `9091`，明确 `README.md` 中 Linux 环境下 `DATA_BIND_HOST` 与 `dev up` / `dev grant` 的生效顺序，对齐 `AGENTS.md`、`Makefile`、`docs/monitoring.md` 及监控示例文件中的容器环境变量与命名表述。

## v0.3.1

- **私有化与跨平台解耦**：全部 8 个基础设施镜像（MongoDB / Redis / APISIX / 5 个监控组件）统一支持可选私仓前缀 `IMAGE_PREFIX`（非空须以 `/` 结尾，仍严格保留 `monitoring/images.env` 钉死版本不被覆盖），联动 `Makefile`、`monitoring/check.sh` 与 `tools/export_images.sh`；`stacks/monitor-agent.yaml` 支持通过 `DOCKER_DATA_ROOT` / `DOCKER_SOCK` 覆盖自定义 Docker 数据盘与 socket 路径（强制绝对路径校验）；清除 `.github/workflows/ci.yml` 中的个人仓库名硬编码与示例配置/文档中写死的 `/data/apps/...` 及 GitHub 平台绑定措辞。

## v0.3.0

- **7 层 LB + 无证书 APISIX 9080 减法改造**：公网域名与 HTTPS/WSS 证书统一由运维 7 层 LB 终结，APISIX 仅在内网监听明文 HTTP/WS `9080`；彻底移除 `9443`、`ssl-set`、`certs/`、`ssl_metrics.prom`、证书到期告警、`9091` Lua 合并代理及 `UID 636 / 0600 / 0640` 权限判断；`ingress/config.yaml` 静态设置 `real_ip_from: ["0.0.0.0/0"]` + `real_ip_recursive: "off"` 跨云零配置透传真实玩家 IP，并以 `vars: [["realip_remote_addr", "==", "127.0.0.1"]]` 锁定 `/_ingress/rev` 防外部伪造；Alloy 直接抓取 `9092/apisix/prometheus/metrics`。
- **全环境统一环境变量凭证与最小权限账号签发**：`stacks/data.yaml` 切换为 Docker Compose `secrets: environment:`（`MONGO_PASSWORD` / `REDIS_PASSWORD`），移除 `SECRETS_DIR` 与 Linux UID 999 权限校验；`dev init` 直接生成 `0600` 的 `envs/data.local.env`，新增 `dev grant <APP_NAME> <AREA_ID>` 签发 MongoDB 单库 `dbOwner` + Redis 7.2 持久化 ACL（`/data/users.acl`）并输出单份 `0600` `grants/<APP_NAME>_<AREA_ID>.env`，新增 `dev ingress <cmd...>` 快捷封装。
- **云内网安全组绑定放开与多项目监控隔离**：生产 `prod-apisix` 与 `prod-monitor-center` 默认监听 `0.0.0.0`（访问控制交云安全组白名单），放行云内网 `100.64.0.0/10`，仍严禁映射 `9090/9091/9092/9180`；Alloy 自动从 `skynet.node` 提取低基数 `app` / `area` 标签（Prometheus + Loki），3 份 Grafana 看板新增 `$app` / `$area` 级联筛选；`tools/check_infra.py` 统一接管 `run.sh` 渲染校验，消除重复 AWK YAML 解析。

## v0.2.0

- **生产单角色幂等 `init` 与集群机器角色矩阵**：为 `prod-monitor-center`、`prod-apisix-<序号>`、`prod-monitor-agent` 统一提供幂等 `init` 子命令（`init → 改 local.env → check → up`），补齐集群机器角色安装矩阵与回归测试，移除部署文档硬编码版本号并新增禁止擅自升级已部署版本红线。
- **适配 `skynet_game v0.3.0` 夹具路径与四仓导航**：同步 `tests/ingress_smoke.sh` 与 `tests/shared_dev_e2e_test.sh` 读取 `$SKYNET_GAME_DIR/server/tests/fixtures/app/`，在 `README.md` 顶部补充四仓职责导航（新建游戏仓唯一入口为 `skynet_app`）。

## v0.1.2

- **单清单归属与建容器预检收口**：`run.sh` 单清单模式改为除纯本地只读命令（`config` / `version`）外默认全部执行 Compose 项目 `working_dir` 归属校验（覆盖 `pause` / `unpause` / `run` / `exec` 等全部透传子命令，Docker 查询失败 fail-closed）；同时将 `create` / `run` 纳入 `check_single_env` 强制预检，阻断借 `create` + `start` 绕过端口与配置红线。
- **离线镜像导出归档与清单一致性**：`tools/export_images.sh` 调整为先完成归档与清单两个临时文件生成，再统一原子替换正式文件，杜绝 `docker image inspect` 中途失败留下「新归档 + 旧清单」。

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
