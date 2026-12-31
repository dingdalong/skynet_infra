#!/bin/sh
# 公共基础设施唯一部署入口（零子模块、版本化程序目录 + 固定 --project-dir 状态目录）：
# 用法：
#   开发环境公共组（data / ingress / monitor）：
#     sh run.sh [--project-dir <状态目录>] dev init [--groups <data[,ingress][,monitor]>]
#     sh run.sh [--project-dir <状态目录>] dev check
#     sh run.sh [--project-dir <状态目录>] dev up [docker compose up 附加参数...]
#     sh run.sh [--project-dir <状态目录>] dev status
#     sh run.sh [--project-dir <状态目录>] dev stop <data|ingress|monitor>
#   单清单直接操作（data / ingress / monitor / prod-apisix[-<序号>] / prod-monitor-center / prod-monitor-agent）：
#     sh run.sh [--project-dir <状态目录>] <prod-monitor-center|prod-monitor-agent|prod-apisix[-<序号>]> init
#     sh run.sh [--project-dir <状态目录>] <环境> <check|up|stop|down|config|任意 docker compose 子命令> [参数...]
set -eu

# 清理宿主机 Compose 控制环境变量，防止外部注入覆写项目名、清单或 profile。
unset COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PROFILES COMPOSE_ENV_FILES COMPOSE_PATH_SEPARATOR

INFRA_ROOT=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
export INFRA_ROOT
CTL_SH="$INFRA_ROOT/ingress/apisix-ctl.sh"

usage() {
    printf '用法:\n' >&2
    printf '  sh run.sh [--project-dir <状态目录>] dev <init [--groups <data[,ingress][,monitor]>]|check|up|status|stop <group>>\n' >&2
    printf '  sh run.sh [--project-dir <状态目录>] <prod-monitor-center|prod-monitor-agent|prod-apisix[-<序号>]> init\n' >&2
    printf '  sh run.sh [--project-dir <状态目录>] <环境> <check|up|stop|down|config|任意 docker compose 子命令> [参数...]\n' >&2
    printf '可选单清单环境: %s\n' \
        "$(ls "$INFRA_ROOT/envs" | sed -n '/\.local\.env/d; s/\.env$//p' | tr '\n' ' ')" >&2
    exit 1
}

RAW_PROJECT_DIR=${INFRA_PROJECT_DIR:-$INFRA_ROOT}
if [ "${1:-}" = "--project-dir" ]; then
    if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        usage
    fi
    RAW_PROJECT_DIR=$2
    shift 2
fi

[ $# -ge 2 ] || usage
env_name=$1
cmd=$2
shift 2

read_env_value() {
    file=$1
    target_key=$2
    [ -f "$file" ] || return 0
    awk -v k="$target_key" '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        {
            idx = index($0, "=")
            if (idx > 0) {
                key = substr($0, 1, idx - 1)
                val = substr($0, idx + 1)
                if (key == k) {
                    sub(/\r$/, "", val)
                    out = val
                }
            }
        }
        END { if (out != "") print out }
    ' "$file"
}

# 强制校验 Compose 项目归属（fail-closed：Docker 查询失败或项目由其他状态目录管理一律拒绝）
check_project_ownership() {
    proj=$1
    expected_dir=$2
    if ! command -v docker >/dev/null 2>&1; then
        printf '错误: 找不到 docker 命令，无法校验项目 %s 的归属目录\n' "$proj" >&2
        exit 1
    fi
    if ! raw_wds=$(docker ps -a --filter "label=com.docker.compose.project=$proj" \
        --format '{{.Label "com.docker.compose.project.working_dir"}}'); then
        printf '错误: 查询 Docker 容器归属失败（project=%s），为防误接管拒绝继续操作\n' "$proj" >&2
        exit 1
    fi
    if [ -n "$raw_wds" ]; then
        old_ifs=$IFS
        IFS='
'
        for wd in $raw_wds; do
            IFS=$old_ifs
            if [ -n "$wd" ] && [ "$wd" != "$expected_dir" ]; then
                printf '错误: 项目 %s 已由其他状态目录管理（%s），当前目录（%s）拒绝接管\n' \
                    "$proj" "$wd" "$expected_dir" >&2
                exit 1
            fi
        done
        IFS=$old_ifs
    fi
}

require_abs_path() {
    val=$1
    label=$2
    case "$val" in
        /*) return 0 ;;
        *)
            printf '错误: %s 必须为绝对路径（不能使用相对路径），当前值: %s\n' "$label" "${val:-<empty>}" >&2
            exit 1
            ;;
    esac
}

write_atomic_noclobber() {
    src_tmp=$1
    dst_path=$2
    python3 - "$src_tmp" "$dst_path" <<'PY'
import errno, os, sys
src, dst = sys.argv[1], sys.argv[2]
try:
    os.link(src, dst)
except OSError as exc:
    if exc.errno == errno.EEXIST:
        sys.stderr.write(f"错误: 目标文件已存在（并发冲突），拒绝覆盖: {dst}\n")
        sys.exit(1)
    raise
finally:
    try:
        os.unlink(src)
    except FileNotFoundError:
        pass
PY
}

check_regular_or_missing() {
    target_path=$1
    label=$2
    if [ -L "$target_path" ]; then
        printf '错误: %s 不允许是符号链接: %s\n' "$label" "$target_path" >&2
        exit 1
    fi
    if [ -e "$target_path" ] && [ ! -f "$target_path" ]; then
        printf '错误: %s 不是普通文件: %s\n' "$label" "$target_path" >&2
        exit 1
    fi
}

run_prod_init_locked() {
    env=$1
    role=$2

    envs_dir="$PROJECT_DIR/envs"
    if [ -L "$envs_dir" ]; then
        printf '错误: envs 目录不允许是符号链接: %s\n' "$envs_dir" >&2
        exit 1
    fi
    if [ -e "$envs_dir" ] && [ ! -d "$envs_dir" ]; then
        printf '错误: envs 路径不是目录: %s\n' "$envs_dir" >&2
        exit 1
    fi

    local_f="$envs_dir/$env.local.env"
    am_file="$PROJECT_DIR/alertmanager.yml"

    # 先校验全部目标路径，再执行任何目录/文件写入（fail-closed，避免半成品）。
    check_regular_or_missing "$local_f" "$env.local.env"
    if [ "$role" = "prod-monitor-center" ]; then
        check_regular_or_missing "$am_file" "alertmanager.yml"
        default_am_dir="$INFRA_ROOT/monitoring/alertmanager"
        am_parent=$(CDPATH= cd -P "$(dirname "$am_file")" && pwd)
        if [ "$am_parent" = "$default_am_dir" ]; then
            printf '错误: prod-monitor-center 状态目录禁止指向仓内默认 Alertmanager 配置目录: %s\n' "$am_parent" >&2
            exit 1
        fi
    fi

    mkdir -p "$envs_dir"

    case "$role" in
        prod-monitor-agent)
            if [ ! -f "$local_f" ]; then
                tmp_lf="$envs_dir/.$env.local.env.tmp.$$"
                cat "$INFRA_ROOT/envs/prod-monitor-agent.local.env.example" > "$tmp_lf"
                write_atomic_noclobber "$tmp_lf" "$local_f"
                printf '  [INIT] 已创建采集端配置模板: %s\n' "$local_f"
            else
                printf '  [KEEP] 保留已有采集端配置: %s\n' "$local_f"
            fi
            printf '生产角色 %s 初始化完成（状态目录=%s）\n' "$env" "$PROJECT_DIR"
            printf '下一步: 请修改 %s，填写必填项 PROMETHEUS_REMOTE_WRITE_URL、LOKI_PUSH_URL、ALLOY_HOST_INSTANCE 后执行 check / up。\n' "$local_f"
            ;;
        prod-monitor-center)
            if [ ! -f "$am_file" ]; then
                tmp_am="$PROJECT_DIR/.alertmanager.yml.tmp.$$"
                cat "$INFRA_ROOT/monitoring/alertmanager/alertmanager.yml" > "$tmp_am"
                chmod 0644 "$tmp_am"
                write_atomic_noclobber "$tmp_am" "$am_file"
                printf '  [INIT] 已创建仓外 Alertmanager 配置起点: %s\n' "$am_file"
            else
                printf '  [KEEP] 保留已有 Alertmanager 配置: %s\n' "$am_file"
            fi
            if [ ! -f "$local_f" ]; then
                tmp_lf="$envs_dir/.$env.local.env.tmp.$$"
                python3 - "$INFRA_ROOT/envs/prod-monitor-center.local.env.example" "$tmp_lf" "$am_file" <<'PY'
import sys
src, dst, am_path = sys.argv[1], sys.argv[2], sys.argv[3]
out_lines = []
replaced = False
with open(src, "r", encoding="utf-8") as fh:
    for line in fh:
        if line.startswith("ALERTMANAGER_CONFIG_FILE="):
            out_lines.append(f"ALERTMANAGER_CONFIG_FILE={am_path}\n")
            replaced = True
        else:
            out_lines.append(line)
if not replaced:
    out_lines.append(f"ALERTMANAGER_CONFIG_FILE={am_path}\n")
with open(dst, "w", encoding="utf-8") as fh:
    fh.writelines(out_lines)
PY
                write_atomic_noclobber "$tmp_lf" "$local_f"
                printf '  [INIT] 已创建中心监控配置模板: %s (ALERTMANAGER_CONFIG_FILE=%s)\n' "$local_f" "$am_file"
            else
                printf '  [KEEP] 保留已有中心监控配置: %s\n' "$local_f"
            fi
            printf '生产角色 %s 初始化完成（状态目录=%s）\n' "$env" "$PROJECT_DIR"
            printf '下一步: 请修改 %s 中的 CENTER_BIND_HOST 与 GRAFANA_ADMIN_PASSWORD，并将 %s 中的 "null" 接收器替换为真实告警通知渠道后再执行 check / up。\n' \
                "$local_f" "$am_file"
            ;;
        prod-apisix)
            if [ ! -f "$local_f" ]; then
                tmp_lf="$envs_dir/.$env.local.env.tmp.$$"
                cat "$INFRA_ROOT/envs/prod-apisix.local.env.example" > "$tmp_lf"
                write_atomic_noclobber "$tmp_lf" "$local_f"
                printf '  [INIT] 已创建接入节点配置模板: %s\n' "$local_f"
            else
                printf '  [KEEP] 保留已有接入节点配置: %s\n' "$local_f"
            fi
            printf '生产角色 %s 初始化完成（状态目录=%s）\n' "$env" "$PROJECT_DIR"
            printf '下一步: 请核对 %s 中的 APISIX_NODE_NAME、APISIX_PROXY_BIND_HOST 与 INGRESS_LIVE_DIR（须仓外绝对路径且 uid 636 可读）后再执行 check / up。\n' "$local_f"
            ;;
    esac
}

prod_init_cmd() {
    env=$1
    shift

    if [ $# -gt 0 ]; then
        printf '错误: %s init 不支持附加参数: %s\n' "$env" "$*" >&2
        exit 1
    fi

    role=""
    case "$env" in
        data|ingress|monitor)
            printf '错误: 开发公共组 %s 不支持单清单 init，请改用: sh run.sh [--project-dir <状态目录>] dev init --groups %s\n' \
                "$env" "$env" >&2
            exit 1
            ;;
        prod-monitor-center)
            role="prod-monitor-center"
            ;;
        prod-monitor-agent)
            role="prod-monitor-agent"
            ;;
        prod-apisix)
            role="prod-apisix"
            ;;
        prod-apisix-*)
            suffix=${env#prod-apisix-}
            case "$suffix" in
                ''|*[!0-9]*)
                    printf '错误: prod-apisix 序号必须为非空数字（如 prod-apisix-1），当前值: %s\n' "$env" >&2
                    exit 1
                    ;;
            esac
            role="prod-apisix"
            ;;
        *)
            printf '错误: %s 不支持单清单 init（仅支持 prod-monitor-center、prod-monitor-agent、prod-apisix[-<序号>]；开发组请使用 dev init --groups ...）\n' \
                "$env" >&2
            exit 1
            ;;
    esac

    if { [ -e "$RAW_PROJECT_DIR" ] || [ -L "$RAW_PROJECT_DIR" ]; } && [ ! -d "$RAW_PROJECT_DIR" ]; then
        printf '错误: 状态路径不是目录: %s\n' "$RAW_PROJECT_DIR" >&2
        exit 1
    fi
    if [ ! -d "$RAW_PROJECT_DIR" ]; then
        mkdir -p "$RAW_PROJECT_DIR"
    fi
    PROJECT_DIR=$(CDPATH= cd -P "$RAW_PROJECT_DIR" && pwd)

    if [ "${_SKYNET_INFRA_PROD_INIT_LOCKED:-0}" = "1" ]; then
        run_prod_init_locked "$env" "$role"
        return 0
    fi

    exec python3 - "$PROJECT_DIR" "$0" "$env" <<'PY'
import fcntl, hashlib, os, subprocess, sys

project_dir, script_path, env_name = sys.argv[1], sys.argv[2], sys.argv[3]
digest = hashlib.sha256(os.path.realpath(project_dir).encode("utf-8")).hexdigest()[:16]
lock_path = f"/tmp/skynet-infra-init-{digest}.lock"
fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX)
    env = os.environ.copy()
    env["_SKYNET_INFRA_PROD_INIT_LOCKED"] = "1"
    res = subprocess.run(["sh", script_path, "--project-dir", project_dir, env_name, "init"], env=env)
    sys.exit(res.returncode)
finally:
    os.close(fd)
PY
}

# ==============================================================================
# 一、单清单模式（data / ingress / monitor / prod-apisix[-N] / prod-monitor-center / prod-monitor-agent）
# ==============================================================================
run_single_env() {
    env=$1
    subcmd=$2
    shift 2

    if [ "$subcmd" = "init" ]; then
        prod_init_cmd "$env" "$@"
        return 0
    fi

    if [ ! -d "$RAW_PROJECT_DIR" ]; then
        printf '状态目录不存在: %s\n' "$RAW_PROJECT_DIR" >&2
        exit 1
    fi
    PROJECT_DIR=$(CDPATH= cd -P "$RAW_PROJECT_DIR" && pwd)

    case "$subcmd" in
        -*)
            printf '禁止以全局选项开头作为子命令: %s\n' "$subcmd" >&2
            exit 1
            ;;
    esac

    manifest=
    local_env=
    case "$env" in
        ''|*.local|*[!A-Za-z0-9_-]*) ;;
        *)
            manifest_base=${env%%-[0-9]*}
            manifest="$INFRA_ROOT/envs/$manifest_base.env"
            local_env="$PROJECT_DIR/envs/$env.local.env"
            ;;
    esac
    if [ -z "$manifest" ] || [ ! -f "$manifest" ]; then
        usage
    fi

    for f in "$manifest" "$local_env"; do
        if [ -f "$f" ] && grep -Eq '^(COMPOSE_PROJECT_NAME|COMPOSE_PROFILES)=' "$f"; then
            printf '%s 禁止设置 COMPOSE_PROJECT_NAME / COMPOSE_PROFILES（由 run.sh 统一管理）\n' "$f" >&2
            exit 1
        fi
    done

    # 清掉清单写死变量与 local.env 已声明变量，防止宿主机 shell 环境变量盖掉配置。
    while IFS='=' read -r key val || [ -n "$key" ]; do
        case "$key" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac
        case "$val" in *"\${$key"*) ;; *) unset "$key" ;; esac
    done < "$manifest"
    if [ -f "$local_env" ]; then
        while IFS='=' read -r key _ || [ -n "$key" ]; do
            case "$key" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac
            unset "$key"
        done < "$local_env"
    fi

    raw_compose_file=$(sed -n 's/^COMPOSE_FILE=//p' "$manifest" | tail -n 1 | tr -d '\r')
    if [ -z "$raw_compose_file" ]; then
        printf '%s 缺少 COMPOSE_FILE 声明\n' "$manifest" >&2
        exit 1
    fi

    RESOLVED_COMPOSE_FILES=
    USE_MONITOR_IMAGES=0
    old_ifs=$IFS
    IFS=':'
    for cf in $raw_compose_file; do
        IFS=$old_ifs
        [ -n "$cf" ] || continue
        case "$cf" in
            stacks/monitor-*.yaml|*/stacks/monitor-*.yaml) USE_MONITOR_IMAGES=1 ;;
        esac
        case "$cf" in
            /*) resolved=$cf ;;
            *)
                if [ -f "$INFRA_ROOT/$cf" ]; then
                    resolved="$INFRA_ROOT/$cf"
                else
                    printf '找不到 Compose 积木文件: %s（目录 %s）\n' "$cf" "$INFRA_ROOT" >&2
                    exit 1
                fi
                ;;
        esac
        if [ -z "$RESOLVED_COMPOSE_FILES" ]; then
            RESOLVED_COMPOSE_FILES=$resolved
        else
            RESOLVED_COMPOSE_FILES="$RESOLVED_COMPOSE_FILES:$resolved"
        fi
    done
    IFS=$old_ifs

    # 涉及监控栈时，清掉宿主机 5 个监控镜像环境变量，确保 monitoring/images.env 钉死版本不可被宿主机覆写。
    if [ "$USE_MONITOR_IMAGES" -eq 1 ] && [ -f "$INFRA_ROOT/monitoring/images.env" ]; then
        while IFS='=' read -r key _ || [ -n "$key" ]; do
            case "$key" in ''|'#'*|*[!A-Za-z0-9_]*) continue ;; esac
            unset "$key"
        done < "$INFRA_ROOT/monitoring/images.env"
    fi

    check_compose_args() {
        for arg in "$@"; do
            case "$arg" in
                -f*)
                    case "$subcmd" in
                        up|create|run|start) echo '禁止透传 Compose 文件选项 -f' >&2; exit 1 ;;
                    esac ;;
                -p|-p*|--project-name|--project-name=*|--profile|--profile=*|--file|--file=*|--env-file|--env-file=*|--project-directory|--project-directory=*)
                    printf '禁止透传 Compose 全局覆盖参数: %s（项目名、清单与 profile 由 run.sh 统一管理）\n' "$arg" >&2
                    exit 1
                    ;;
            esac
        done
    }

    run_compose() {
        proj_name=$1
        shift
        if [ -f "$local_env" ] && [ "$USE_MONITOR_IMAGES" -eq 1 ]; then
            COMPOSE_FILE="$RESOLVED_COMPOSE_FILES" docker compose \
                --project-name "$proj_name" --project-directory "$PROJECT_DIR" \
                --env-file "$local_env" --env-file "$manifest" --env-file "$INFRA_ROOT/monitoring/images.env" "$@"
        elif [ -f "$local_env" ]; then
            COMPOSE_FILE="$RESOLVED_COMPOSE_FILES" docker compose \
                --project-name "$proj_name" --project-directory "$PROJECT_DIR" \
                --env-file "$local_env" --env-file "$manifest" "$@"
        elif [ "$USE_MONITOR_IMAGES" -eq 1 ]; then
            COMPOSE_FILE="$RESOLVED_COMPOSE_FILES" docker compose \
                --project-name "$proj_name" --project-directory "$PROJECT_DIR" \
                --env-file "$manifest" --env-file "$INFRA_ROOT/monitoring/images.env" "$@"
        else
            COMPOSE_FILE="$RESOLVED_COMPOSE_FILES" docker compose \
                --project-name "$proj_name" --project-directory "$PROJECT_DIR" \
                --env-file "$manifest" "$@"
        fi
    }

    # 统一在 run.sh 派生唯一 Compose 项目名：
    # - data / ingress / monitor -> skynet-infra-dev-<组>
    # - prod-apisix[-<序号>] -> skynet-infra-ingress-<STACK_ID>
    # - prod-monitor-center -> skynet-infra-monitor-center
    # - prod-monitor-agent -> skynet-infra-monitor-agent
    case "$manifest_base" in
        data|ingress|monitor)
            COMPOSE_PROJECT="skynet-infra-dev-$manifest_base"
            ;;
        prod-apisix)
            probe_env=$(run_compose "skynet-infra-probe" config --environment)
            resolved_stack_id=$(printf '%s\n' "$probe_env" | sed -n 's/^STACK_ID=//p' | tail -n 1 | tr -d '\r')
            [ -n "$resolved_stack_id" ] || resolved_stack_id="apisix"
            COMPOSE_PROJECT="skynet-infra-ingress-${resolved_stack_id}"
            ;;
        prod-monitor-center)
            COMPOSE_PROJECT="skynet-infra-monitor-center"
            ;;
        prod-monitor-agent)
            COMPOSE_PROJECT="skynet-infra-monitor-agent"
            ;;
        *)
            COMPOSE_PROJECT="skynet-infra-${env}"
            ;;
    esac

    # 校验 docker compose config 渲染后的端口与安全边界红线：
    # - apisix: 禁映 9090/9091/9092/9180；生产（prod*）禁映 9080；9443 仅私网/回环 IPv4
    # - data / monitor-center 所有对外映射端口（mongo/redis/prometheus/alertmanager/loki/grafana）：仅私网/回环 IPv4
    # - 任意声明 skynet.metrics.port 的服务禁止 network_mode: host 或映射该指标端口
    check_rendered_ports() {
        case "$env" in
            prod|prod-*) port_is_prod=1 ;;
            *) port_is_prod=0 ;;
        esac
        printf '%s\n' "$1" | awk -v is_prod="$port_is_prod" '
        function trim_quotes(s) {
            sub(/^[ \t]+/, "", s)
            sub(/[ \t]+$/, "", s)
            if ((substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"") ||
                (substr(s, 1, 1) == "\047" && substr(s, length(s), 1) == "\047")) {
                s = substr(s, 2, length(s) - 2)
            }
            return s
        }
        function is_private_ipv4(ip,    n, p, i, v, n1, n2) {
            if (ip == "") return 0
            n = split(ip, p, ".")
            if (n != 4) return 0
            for (i = 1; i <= 4; i++) {
                if (p[i] !~ /^[0-9]+$/) return 0
                if (length(p[i]) > 1 && substr(p[i], 1, 1) == "0") return 0
                v = p[i] + 0
                if (v < 0 || v > 255) return 0
            }
            n1 = p[1] + 0
            n2 = p[2] + 0
            if (n1 == 127 || n1 == 10) return 1
            if (n1 == 172 && n2 >= 16 && n2 <= 31) return 1
            if (n1 == 192 && n2 == 168) return 1
            return 0
        }
        function flush_port() {
            if (!in_port) return
            if (svc == "apisix" && (target == "9090" || target == "9091" || target == "9092" || target == "9180")) {
                printf "严禁将 apisix 内部端口 (%s) 映射到宿主机\n", target > "/dev/stderr"
                err = 1
            } else if (svc == "apisix" && target == "9080" && is_prod == 1) {
                printf "正式服严禁将 apisix 明文端口 9080 映射到宿主机\n" > "/dev/stderr"
                err = 1
            } else if (svc == "apisix" && target == "9443") {
                if (!is_private_ipv4(host_ip)) {
                    printf "apisix WSS 端口 9443 宿主机绑定地址必须为私网/回环 IPv4（127/10/172.16-31/192.168），当前 host_ip=%s\n", (host_ip == "" ? "<empty>" : host_ip) > "/dev/stderr"
                    err = 1
                }
            } else if ((svc == "mongo" || svc == "redis" || svc == "prometheus" || svc == "alertmanager" || svc == "loki" || svc == "grafana") && target != "") {
                if (!is_private_ipv4(host_ip)) {
                    printf "服务 %s 端口 %s 宿主机绑定地址必须为私网/回环 IPv4（127/10/172.16-31/192.168），当前 host_ip=%s\n", svc, target, (host_ip == "" ? "<empty>" : host_ip) > "/dev/stderr"
                    err = 1
                }
            }
            if (metrics_port[svc] != "" && target == metrics_port[svc]) {
                printf "严禁将 %s 的 skynet.metrics.port (%s) 映射到宿主机\n", svc, target > "/dev/stderr"
                err = 1
            }
            in_port = 0
            target = ""
            host_ip = ""
        }
        function flush_service() {
            flush_port()
            if (svc != "" && metrics_port[svc] != "" && net_mode[svc] == "host") {
                printf "严禁带 skynet.metrics.port 的服务 %s 使用 network_mode: host\n", svc > "/dev/stderr"
                err = 1
            }
        }
        /^services:[ \t]*$/ { flush_service(); in_services = 1; svc = ""; in_ports = 0; in_labels = 0; next }
        /^[^ \t#]/ { flush_service(); in_services = 0; svc = ""; in_ports = 0; in_labels = 0; next }
        !in_services { next }
        /^  [A-Za-z0-9_.-]+:[ \t]*$/ {
            flush_service()
            svc = $1
            sub(/:$/, "", svc)
            in_ports = 0
            in_labels = 0
            next
        }
        /^    network_mode:[ \t]*/ {
            val = $0
            sub(/^    network_mode:[ \t]*/, "", val)
            net_mode[svc] = trim_quotes(val)
            in_ports = 0
            in_labels = 0
            next
        }
        /^    labels:[ \t]*$/ { flush_port(); in_labels = 1; in_ports = 0; next }
        /^    ports:[ \t]*$/ { flush_port(); in_ports = 1; in_labels = 0; next }
        /^    [A-Za-z0-9_.-]+:/ { flush_port(); in_ports = 0; in_labels = 0; next }
        in_labels && /^      skynet\.metrics\.port:/ {
            val = $0
            sub(/^      skynet\.metrics\.port:[ \t]*/, "", val)
            metrics_port[svc] = trim_quotes(val)
            next
        }
        !in_ports { next }
        /^      - / {
            flush_port()
            in_port = 1
            line = $0
            sub(/^      - [ \t]*/, "", line)
            if (line ~ /^target:/) { sub(/^target:[ \t]*/, "", line); target = trim_quotes(line) }
            else if (line ~ /^host_ip:/) { sub(/^host_ip:[ \t]*/, "", line); host_ip = trim_quotes(line) }
            next
        }
        /^        / {
            if (!in_port) next
            line = $0
            sub(/^        /, "", line)
            if (line ~ /^target:/) { sub(/^target:[ \t]*/, "", line); target = trim_quotes(line) }
            else if (line ~ /^host_ip:/) { sub(/^host_ip:[ \t]*/, "", line); host_ip = trim_quotes(line) }
            next
        }
        END {
            flush_service()
            exit err
        }
        '
    }

    check_single_env() {
        rendered=$(run_compose "$COMPOSE_PROJECT" config)
        check_rendered_ports "$rendered"

        missing=0
        for raw_file in $(printf '%s\n' "$rendered" | sed -n '/^secrets:$/,/^[^ ]/s/^ *file: //p'); do
            file=$(printf '%s' "$raw_file" | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//")
            if [ ! -f "$file" ] || [ ! -s "$file" ]; then
                printf '缺少或空密码文件: %s\n' "$file" >&2
                missing=1
            fi
        done
        [ "$missing" -eq 0 ] || exit 1

        # 生产中心监控栈强制校验外部 ALERTMANAGER_CONFIG_FILE 真实存在且不指向仓内默认 null 配置。
        if [ "$manifest_base" = "prod-monitor-center" ]; then
            rendered_json=$(run_compose "$COMPOSE_PROJECT" config --format json)
            printf '%s\n' "$rendered_json" | python3 -c '
import json
from pathlib import Path
import sys

infra_root = Path(sys.argv[1]).resolve()
default_am = (infra_root / "monitoring" / "alertmanager" / "alertmanager.yml").resolve()
cfg = json.load(sys.stdin)
am = (cfg.get("services") or {}).get("alertmanager") or {}
src = None
for vol in am.get("volumes") or []:
    if isinstance(vol, dict) and vol.get("target") == "/etc/alertmanager/alertmanager.yml":
        src = vol.get("source")
        break
if not src:
    sys.stderr.write("错误: prod-monitor-center 缺少 /etc/alertmanager/alertmanager.yml 挂载\n")
    sys.exit(1)
src_path = Path(src).resolve()
if not src_path.is_file() or src_path.stat().st_size == 0:
    sys.stderr.write(f"错误: 生产 ALERTMANAGER_CONFIG_FILE 不存在或为空: {src_path}\n")
    sys.exit(1)
if src_path == default_am or default_am.parent == src_path.parent:
    sys.stderr.write(
        f"错误: 生产环境禁止使用仓内默认 Alertmanager 配置 ({default_am})，"
        "请在外部状态目录提供配置了真实告警接收器的 ALERTMANAGER_CONFIG_FILE\n"
    )
    sys.exit(1)
' "$INFRA_ROOT"
        fi

        # 接入层路径必须为绝对路径且 live 目录禁止落在程序仓库目录内（消除 --project-dir 与 CWD 相对路径解析分歧，防含私钥的 apisix.json 误入 Git）。
        if [ "$manifest_base" = "ingress" ] || [ "$manifest_base" = "prod-apisix" ]; then
            env_dump=$(run_compose "$COMPOSE_PROJECT" config --environment)
            if [ "$manifest_base" = "ingress" ]; then
                raw_ing_home=$(printf '%s\n' "$env_dump" | sed -n 's/^INGRESS_HOME=//p' | tail -n 1 | tr -d '\r')
                require_abs_path "$raw_ing_home" "INGRESS_HOME"
            else
                raw_live_dir=$(printf '%s\n' "$env_dump" | sed -n 's/^INGRESS_LIVE_DIR=//p' | tail -n 1 | tr -d '\r')
                require_abs_path "$raw_live_dir" "INGRESS_LIVE_DIR"
            fi
            rendered_json=$(run_compose "$COMPOSE_PROJECT" config --format json)
            printf '%s\n' "$rendered_json" | python3 -c '
import json
from pathlib import Path
import sys

infra_root = Path(sys.argv[1]).resolve()
cfg = json.load(sys.stdin)
ap = (cfg.get("services") or {}).get("apisix") or {}
for vol in ap.get("volumes") or []:
    if isinstance(vol, dict) and vol.get("target") == "/opt/apisix-live":
        src_path = Path(vol.get("source", "")).resolve()
        if src_path == infra_root or infra_root in src_path.parents:
            sys.stderr.write(
                f"错误: INGRESS_LIVE_DIR 禁止指向程序仓库目录内: {src_path}（仓库根目录: {infra_root}）\n"
            )
            sys.exit(1)
' "$INFRA_ROOT"
        fi

        printf '环境 %s 配置齐全 (project=%s)\n' "$env" "$COMPOSE_PROJECT"
    }

    case "$subcmd" in
        check)
            check_compose_args "$@"
            check_project_ownership "$COMPOSE_PROJECT" "$PROJECT_DIR"
            check_single_env
            ;;
        up)
            check_compose_args "$@"
            check_project_ownership "$COMPOSE_PROJECT" "$PROJECT_DIR"
            check_single_env
            run_compose "$COMPOSE_PROJECT" up -d --remove-orphans "$@"
            ;;
        create|run)
            check_compose_args "$@"
            check_project_ownership "$COMPOSE_PROJECT" "$PROJECT_DIR"
            check_single_env
            run_compose "$COMPOSE_PROJECT" "$subcmd" "$@"
            ;;
        config|version)
            check_compose_args "$@"
            run_compose "$COMPOSE_PROJECT" "$subcmd" "$@"
            ;;
        *)
            check_compose_args "$@"
            check_project_ownership "$COMPOSE_PROJECT" "$PROJECT_DIR"
            run_compose "$COMPOSE_PROJECT" "$subcmd" "$@"
            ;;
    esac
}

# 非 dev 入口直接走单清单模式
if [ "$env_name" != "dev" ]; then
    run_single_env "$env_name" "$cmd" "$@"
    exit 0
fi

# ==============================================================================
# 二、开发环境公共组一键管理模式（dev init / check / up / status / stop <group>）
# ==============================================================================
unset APISIX_GROUP_ADD  # 只使用 ingress.local.env 或清单默认值，和权限预检保持一致。

HAS_DATA=0
HAS_INGRESS=0
HAS_MONITOR=0
SELECTED_GROUPS=""
SELECTED_GROUPS_CSV=""

parse_groups() {
    raw_groups_in=$1
    src_desc=${2:-INFRA_GROUPS}
    if [ -z "$raw_groups_in" ]; then
        printf '%s 缺少非空 INFRA_GROUPS（可选组合: data,ingress,monitor）\n' "$src_desc" >&2
        exit 1
    fi
    HAS_DATA=0
    HAS_INGRESS=0
    HAS_MONITOR=0
    SELECTED_GROUPS=""
    SELECTED_GROUPS_CSV=""
    old_ifs=$IFS
    IFS=','
    for g in $raw_groups_in; do
        IFS=$old_ifs
        g=$(printf '%s' "$g" | tr -d ' \t\r')
        case "$g" in
            data)
                if [ "$HAS_DATA" -eq 1 ]; then
                    printf 'INFRA_GROUPS 含重复组: %s\n' "$g" >&2
                    exit 1
                fi
                HAS_DATA=1
                ;;
            ingress)
                if [ "$HAS_INGRESS" -eq 1 ]; then
                    printf 'INFRA_GROUPS 含重复组: %s\n' "$g" >&2
                    exit 1
                fi
                HAS_INGRESS=1
                ;;
            monitor)
                if [ "$HAS_MONITOR" -eq 1 ]; then
                    printf 'INFRA_GROUPS 含重复组: %s\n' "$g" >&2
                    exit 1
                fi
                HAS_MONITOR=1
                ;;
            '')
                printf 'INFRA_GROUPS 包含空项: %s\n' "$raw_groups_in" >&2
                exit 1
                ;;
            *)
                printf 'INFRA_GROUPS 包含未知组: %s（仅支持 data、ingress、monitor）\n' "$g" >&2
                exit 1
                ;;
        esac
        SELECTED_GROUPS="$SELECTED_GROUPS $g"
        if [ -z "$SELECTED_GROUPS_CSV" ]; then
            SELECTED_GROUPS_CSV="$g"
        else
            SELECTED_GROUPS_CSV="${SELECTED_GROUPS_CSV},${g}"
        fi
    done
    IFS=$old_ifs
}

is_group_selected() {
    case "$1" in
        data) [ "$HAS_DATA" -eq 1 ] ;;
        ingress) [ "$HAS_INGRESS" -eq 1 ] ;;
        monitor) [ "$HAS_MONITOR" -eq 1 ] ;;
        *) return 1 ;;
    esac
}

group_project_name() {
    printf 'skynet-infra-dev-%s' "$1"
}

resolve_secrets_dir() {
    base_dir=$1
    raw_sec=$2
    if [ -z "$raw_sec" ]; then
        printf '错误: data.local.env 缺少 SECRETS_DIR\n' >&2
        exit 1
    fi
    case "$raw_sec" in
        /*) abs_sec=$raw_sec ;;
        *) abs_sec="$base_dir/$raw_sec" ;;
    esac
    case "$abs_sec" in
        *[[:space:]]*)
            printf '错误: 密钥目录路径暂不支持包含空白字符: %s\n' "$abs_sec" >&2
            exit 1
            ;;
    esac
    python3 -c 'import os, sys; print(os.path.normpath(sys.argv[1]))' "$abs_sec"
}

check_secret_file_state() {
    sec_path=$1
    if [ -L "$sec_path" ]; then
        printf '错误: 凭证文件不允许是符号链接: %s\n' "$sec_path" >&2
        exit 1
    fi
    if [ -e "$sec_path" ] && [ ! -f "$sec_path" ]; then
        printf '错误: 凭证路径不是普通文件: %s\n' "$sec_path" >&2
        exit 1
    fi
    if [ -f "$sec_path" ]; then
        if [ ! -s "$sec_path" ] || [ -z "$(tr -d ' \t\r\n' < "$sec_path")" ]; then
            printf '错误: 发现空凭证文件: %s（拒绝覆盖或继续，请人工核查后处理）\n' "$sec_path" >&2
            exit 1
        fi
        return 0
    fi
    return 1
}

print_mongo_secret_perm_diag() {
    mongo_pw=$1
    sec_dir=$(dirname "$mongo_pw")
    printf '错误: MongoDB 8.0 容器内 mongodb 用户（UID 999）无法读取凭证文件: %s\n' "$mongo_pw" >&2
    printf '  说明: mongo:8.0 官方入口脚本会切至 mongodb（UID 999）再读取 /run/secrets/mongo.password。\n' >&2
    ls -ld "$sec_dir" "$mongo_pw" >&2 || true
    printf '  修复建议（脚本不会自动放宽已有文件权限）：\n' >&2
    printf '    - Linux root：保持密钥目录 0700，执行 chown 999:999 %s && chmod 0600 %s\n' "$mongo_pw" "$mongo_pw" >&2
    printf '    - Linux 非 root：安装 acl 后执行 setfacl -m u:999:r %s；若无 ACL 且密钥目录严格为 0700，可对单文件执行 chmod 0604 %s\n' "$mongo_pw" "$mongo_pw" >&2
    printf '    - macOS（OrbStack / Docker Desktop）：确认宿主机目录已开启容器挂载读取权限\n' >&2
}

verify_mongo_secret_readable() {
    mongo_pw=$1
    if command -v docker >/dev/null 2>&1 && docker image inspect mongo:8.0 >/dev/null 2>&1; then
        if ! docker run --rm --network none --entrypoint sh \
            -v "$mongo_pw:/run/secrets/mongo.password:ro" \
            mongo:8.0 -c 'gosu mongodb test -r /run/secrets/mongo.password' >/dev/null 2>&1; then
            print_mongo_secret_perm_diag "$mongo_pw"
            exit 1
        fi
        return 0
    fi
    if [ "$(uname -s)" = "Linux" ]; then
        ok_linux=$(python3 - "$mongo_pw" <<'PY'
import os, shutil, stat, subprocess, sys
p = sys.argv[1]
st = os.stat(p)
if (st.st_uid == 999 and (st.st_mode & stat.S_IRUSR)) or (st.st_gid == 999 and (st.st_mode & stat.S_IRGRP)) or (st.st_mode & stat.S_IROTH):
    print("ok")
    sys.exit(0)
if shutil.which("getfacl"):
    res = subprocess.run(["getfacl", "-p", "-n", p], capture_output=True, text=True)
    if res.returncode == 0:
        for line in res.stdout.splitlines():
            if line.startswith("user:999:r") or line.startswith("group:999:r"):
                print("ok")
                sys.exit(0)
print("fail")
PY
)
        if [ "$ok_linux" != "ok" ]; then
            print_mongo_secret_perm_diag "$mongo_pw"
            exit 1
        fi
    fi
}

query_data_history_strict() {
    data_proj=$(group_project_name data)
    if ! command -v docker >/dev/null 2>&1; then
        printf '错误: 未检测到 docker 命令（Docker 不可用），拒绝生成凭证\n' >&2
        exit 1
    fi
    if ! hist_containers=$(docker ps -a --filter "label=com.docker.compose.project=$data_proj" --format '{{.ID}} {{.Names}}' 2>&1); then
        printf '错误: 查询 Docker 容器失败（Docker 不可用或无权限），拒绝生成凭证:\n%s\n' "$hist_containers" >&2
        exit 1
    fi
    if ! hist_labeled_vols=$(docker volume ls --filter "label=com.docker.compose.project=$data_proj" --format '{{.Name}}' 2>&1); then
        printf '错误: 查询 Docker 数据卷失败（Docker 不可用或无权限），拒绝生成凭证:\n%s\n' "$hist_labeled_vols" >&2
        exit 1
    fi
    if ! all_vol_names=$(docker volume ls --format '{{.Name}}' 2>&1); then
        printf '错误: 查询 Docker 数据卷列表失败（Docker 不可用或无权限），拒绝生成凭证:\n%s\n' "$all_vol_names" >&2
        exit 1
    fi
    hist_named_vols=$(printf '%s\n' "$all_vol_names" | awk -v p="$data_proj" '$0 == p "_mongo_data" || $0 == p "_redis_data" { print }')
    DATA_HIST_CONTAINERS=$hist_containers
    DATA_HIST_VOLUMES=$(printf '%s\n%s\n' "$hist_labeled_vols" "$hist_named_vols" | sed '/^$/d' | sort -u)
}

generate_secret_file() {
    sec_dir=$1
    sec_name=$2
    dst_path="$sec_dir/$sec_name"
    if ! command -v openssl >/dev/null 2>&1; then
        printf '错误: 缺少 openssl 命令，无法生成随机凭证\n' >&2
        exit 1
    fi
    secret_val=$(openssl rand -hex 32)
    case "$secret_val" in
        *[!0-9a-fA-F]*)
            printf '错误: openssl 生成的随机串格式异常\n' >&2
            exit 1
            ;;
    esac
    if [ "${#secret_val}" -ne 64 ]; then
        printf '错误: openssl 生成的随机串长度异常（期望 64 字符 hex）\n' >&2
        exit 1
    fi
    tmp_path="$sec_dir/.${sec_name}.tmp.$$"
    (
        umask 077
        printf '%s\n' "$secret_val" > "$tmp_path"
        chmod 0600 "$tmp_path"
    )
    if [ "$sec_name" = "mongo.password" ] && [ "$(uname -s)" = "Linux" ]; then
        if [ "$(id -u)" -eq 0 ]; then
            chown 999:999 "$tmp_path"
            chmod 0600 "$tmp_path"
        else
            acl_ok=0
            if command -v setfacl >/dev/null 2>&1 && setfacl -m u:999:r "$tmp_path" >/dev/null 2>&1; then
                acl_ok=1
            fi
            if [ "$acl_ok" -eq 0 ]; then
                dir_is_private=$(python3 - "$sec_dir" <<'PY'
import os, stat, sys
st = os.stat(sys.argv[1])
print("1" if (st.st_uid == os.getuid() and (stat.S_IMODE(st.st_mode) & 0o077) == 0) else "0")
PY
)
                if [ "$dir_is_private" = "1" ]; then
                    chmod 0604 "$tmp_path"
                fi
            fi
        fi
    fi
    if ! write_atomic_noclobber "$tmp_path" "$dst_path"; then
        rm -f "$tmp_path"
        exit 1
    fi
}

run_init_locked() {
    cli_groups=$1
    DEV_LOCAL="$PROJECT_DIR/dev.local.env"

    if [ -L "$DEV_LOCAL" ] || { [ -e "$DEV_LOCAL" ] && [ ! -f "$DEV_LOCAL" ]; }; then
        printf '错误: dev.local.env 不是普通文件: %s\n' "$DEV_LOCAL" >&2
        exit 1
    fi

    if [ -f "$DEV_LOCAL" ]; then
        existing_groups=$(read_env_value "$DEV_LOCAL" "INFRA_GROUPS")
        parse_groups "$existing_groups" "$DEV_LOCAL"
        existing_csv="$SELECTED_GROUPS_CSV"
        if [ -n "$cli_groups" ]; then
            parse_groups "$cli_groups" "--groups"
            if [ "$SELECTED_GROUPS_CSV" != "$existing_csv" ]; then
                printf '错误: %s 已配置 INFRA_GROUPS=%s，与 --groups=%s 不一致，拒绝覆盖\n' \
                    "$DEV_LOCAL" "$existing_csv" "$SELECTED_GROUPS_CSV" >&2
                exit 1
            fi
        fi
    else
        init_groups=${cli_groups:-data}
        parse_groups "$init_groups" "--groups"
    fi

    # 先校验全部前置条件再落盘文件，避免 Docker 不可用或存在历史数据卷时留下半成品配置。
    need_gen_mongo=0
    need_gen_redis=0
    secrets_abs=""
    if is_group_selected data; then
        data_local_probe="$PROJECT_DIR/envs/data.local.env"
        if [ -f "$data_local_probe" ]; then
            raw_sec=$(read_env_value "$data_local_probe" "SECRETS_DIR")
        else
            raw_sec=$(read_env_value "$INFRA_ROOT/envs/data.local.env.example" "SECRETS_DIR")
        fi
        secrets_abs=$(resolve_secrets_dir "$PROJECT_DIR" "$raw_sec")
        if [ -L "$secrets_abs" ] || { [ -e "$secrets_abs" ] && [ ! -d "$secrets_abs" ]; }; then
            printf '错误: SECRETS_DIR 不是普通目录: %s\n' "$secrets_abs" >&2
            exit 1
        fi
        if check_secret_file_state "$secrets_abs/mongo.password"; then
            need_gen_mongo=0
        else
            need_gen_mongo=1
        fi
        if check_secret_file_state "$secrets_abs/redis.password"; then
            need_gen_redis=0
        else
            need_gen_redis=1
        fi

        query_data_history_strict

        if [ "$need_gen_mongo" -eq 1 ] || [ "$need_gen_redis" -eq 1 ]; then
            if [ -n "$DATA_HIST_CONTAINERS" ] || [ -n "$DATA_HIST_VOLUMES" ]; then
                printf '错误: 检测到已存在的 %s 历史容器或数据卷，但凭证文件缺失，拒绝生成新密码（防止与已有 MongoDB/Redis 数据卷认证失败）：\n' \
                    "$(group_project_name data)" >&2
                if [ -n "$DATA_HIST_CONTAINERS" ]; then
                    printf '  历史容器:\n%s\n' "$DATA_HIST_CONTAINERS" >&2
                fi
                if [ -n "$DATA_HIST_VOLUMES" ]; then
                    printf '  历史数据卷:\n%s\n' "$DATA_HIST_VOLUMES" >&2
                fi
                printf '  处理方式: 请恢复原始凭证文件；若确认可丢弃历史开发数据，请先清理对应容器与数据卷后再执行 dev init。\n' >&2
                exit 1
            fi
        fi
    fi

    # 外部状态目录只保存本机覆写（dev.local.env / envs/*.local.env / secrets），绝不复制基础清单或源目录本机配置。
    if [ ! -f "$DEV_LOCAL" ]; then
        tmp_dl="$PROJECT_DIR/.dev.local.env.tmp.$$"
        printf 'INFRA_GROUPS=%s\n' "$SELECTED_GROUPS_CSV" > "$tmp_dl"
        write_atomic_noclobber "$tmp_dl" "$DEV_LOCAL"
        printf '  [INIT] 已创建公共组选择配置: %s (INFRA_GROUPS=%s)\n' "$DEV_LOCAL" "$SELECTED_GROUPS_CSV"
    else
        printf '  [KEEP] 保留已有公共组选择配置: %s (INFRA_GROUPS=%s)\n' "$DEV_LOCAL" "$SELECTED_GROUPS_CSV"
    fi

    mkdir -p "$PROJECT_DIR/envs"
    for grp in data ingress monitor; do
        is_group_selected "$grp" || continue
        local_f="$PROJECT_DIR/envs/$grp.local.env"
        if [ ! -f "$local_f" ]; then
            tmp_lf="$PROJECT_DIR/envs/.$grp.local.env.tmp.$$"
            cat "$INFRA_ROOT/envs/$grp.local.env.example" > "$tmp_lf"
            write_atomic_noclobber "$tmp_lf" "$local_f"
            printf '  [INIT] 已创建组配置模板: %s\n' "$local_f"
        else
            printf '  [KEEP] 保留已有组配置: %s\n' "$local_f"
        fi
    done

    if is_group_selected data; then
        if [ "$need_gen_mongo" -eq 1 ] || [ "$need_gen_redis" -eq 1 ]; then
            if [ ! -d "$secrets_abs" ]; then
                (umask 077 && mkdir -p "$secrets_abs")
                chmod 0700 "$secrets_abs"
            fi
            if [ "$need_gen_mongo" -eq 1 ]; then
                generate_secret_file "$secrets_abs" "mongo.password"
                printf '  [INIT] 已生成数据库凭证: %s/mongo.password\n' "$secrets_abs"
            else
                printf '  [KEEP] 保留已有数据库凭证: %s/mongo.password\n' "$secrets_abs"
            fi
            if [ "$need_gen_redis" -eq 1 ]; then
                generate_secret_file "$secrets_abs" "redis.password"
                printf '  [INIT] 已生成数据库凭证: %s/redis.password\n' "$secrets_abs"
            else
                printf '  [KEEP] 保留已有数据库凭证: %s/redis.password\n' "$secrets_abs"
            fi
        else
            printf '  [KEEP] 保留已有数据库凭证: %s/{mongo.password,redis.password}\n' "$secrets_abs"
        fi
        verify_mongo_secret_readable "$secrets_abs/mongo.password"
    fi

    printf '公共设施初始化完成（状态目录=%s, 组:%s）\n' "$PROJECT_DIR" "$SELECTED_GROUPS"
}

init_cmd() {
    cli_groups=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --groups)
                if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
                    usage
                fi
                cli_groups=$2
                shift 2
                ;;
            --groups=*)
                cli_groups=${1#--groups=}
                [ -n "$cli_groups" ] || usage
                shift
                ;;
            *)
                printf 'dev init 不支持的参数: %s\n' "$1" >&2
                usage
                ;;
        esac
    done

    if [ -e "$RAW_PROJECT_DIR" ] && [ ! -d "$RAW_PROJECT_DIR" ]; then
        printf '错误: 状态路径不是目录: %s\n' "$RAW_PROJECT_DIR" >&2
        exit 1
    fi
    if [ ! -d "$RAW_PROJECT_DIR" ]; then
        mkdir -p "$RAW_PROJECT_DIR"
    fi
    PROJECT_DIR=$(CDPATH= cd -P "$RAW_PROJECT_DIR" && pwd)

    if [ "${_SKYNET_INFRA_INIT_LOCKED:-0}" = "1" ]; then
        run_init_locked "$cli_groups"
        return 0
    fi

    exec python3 - "$PROJECT_DIR" "$0" "$cli_groups" <<'PY'
import fcntl, hashlib, os, subprocess, sys

project_dir, script_path, cli_groups = sys.argv[1], sys.argv[2], sys.argv[3]
digest = hashlib.sha256(os.path.realpath(project_dir).encode("utf-8")).hexdigest()[:16]
lock_path = f"/tmp/skynet-infra-init-{digest}.lock"
fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX)
    env = os.environ.copy()
    env["_SKYNET_INFRA_INIT_LOCKED"] = "1"
    cmd = ["sh", script_path, "--project-dir", project_dir, "dev", "init"]
    if cli_groups:
        cmd.extend(["--groups", cli_groups])
    res = subprocess.run(cmd, env=env)
    sys.exit(res.returncode)
finally:
    os.close(fd)
PY
}

if [ "$cmd" = "init" ]; then
    init_cmd "$@"
    exit 0
fi

if [ ! -d "$RAW_PROJECT_DIR" ]; then
    printf '状态目录不存在: %s\n' "$RAW_PROJECT_DIR" >&2
    exit 1
fi
PROJECT_DIR=$(CDPATH= cd -P "$RAW_PROJECT_DIR" && pwd)

DEV_LOCAL="$PROJECT_DIR/dev.local.env"
if [ ! -f "$DEV_LOCAL" ]; then
    printf '缺少本机公共组选择配置: %s（请执行 sh run.sh dev init 或参考 %s 创建并设置 INFRA_GROUPS）\n' \
        "$DEV_LOCAL" "$INFRA_ROOT/dev.local.env.example" >&2
    exit 1
fi

raw_groups=$(read_env_value "$DEV_LOCAL" "INFRA_GROUPS")
parse_groups "$raw_groups" "$DEV_LOCAL"

check_group_ownership() {
    check_project_ownership "$(group_project_name "$1")" "$PROJECT_DIR"
}

ingress_ctl() {
    ing_local="$PROJECT_DIR/envs/ingress.local.env"
    ing_home=$(read_env_value "$ing_local" "INGRESS_HOME")
    ing_owner=$(read_env_value "$ing_local" "INGRESS_FILE_OWNER")
    ing_group=$(read_env_value "$ing_local" "INGRESS_FILE_GROUP")
    ing_gadd=$(read_env_value "$ing_local" "APISIX_GROUP_ADD")
    [ -n "$ing_gadd" ] || ing_gadd="636"
    if [ -z "$ing_home" ]; then
        printf '%s 缺少 INGRESS_HOME\n' "$ing_local" >&2
        exit 1
    fi
    require_abs_path "$ing_home" "INGRESS_HOME"
    INGRESS_HOME="$ing_home" \
    INGRESS_FILE_OWNER="$ing_owner" \
    INGRESS_FILE_GROUP="$ing_group" \
    APISIX_GROUP_ADD="$ing_gadd" \
        sh "$CTL_SH" "$@"
}

check_all() {
    for grp in data ingress monitor; do
        is_group_selected "$grp" || continue
        local_f="$PROJECT_DIR/envs/$grp.local.env"
        if [ ! -f "$local_f" ]; then
            printf '已选中公共组 %s，但缺少本机配置: %s（请参考 %s/envs/%s.local.env.example 创建或先执行 dev init）\n' \
                "$grp" "$local_f" "$INFRA_ROOT" "$grp" >&2
            exit 1
        fi
        check_group_ownership "$grp"
        if [ "$grp" = "ingress" ]; then
            ingress_ctl check-perms
        fi
        sh "$INFRA_ROOT/run.sh" --project-dir "$PROJECT_DIR" "$grp" check
    done
    printf '公共设施静态预检通过（组:%s）\n' "$SELECTED_GROUPS"
}

wait_project_healthy() {
    proj=$1
    timeout_sec=${2:-90}
    shift 2
    expected_services="$*"
    deadline=$(( $(date +%s) + timeout_sec ))
    while true; do
        all_ok=1
        detail=""
        for svc in $expected_services; do
            cid=$(docker ps -a --filter "label=com.docker.compose.project=$proj" \
                --filter "label=com.docker.compose.service=$svc" --format '{{.ID}}' | head -n 1)
            if [ -z "$cid" ]; then
                all_ok=0
                detail="$detail $svc=missing"
                continue
            fi
            st=$(docker inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid" 2>/dev/null || echo "unknown|unknown")
            run_st=${st%%|*}
            hlth_st=${st#*|}
            if [ "$run_st" = "exited" ] || [ "$run_st" = "dead" ]; then
                printf '公共服务 %s (%s) 启动失败，状态=%s\n' "$svc" "$proj" "$st" >&2
                logs_tail=$(docker logs --tail 30 "$cid" 2>&1 || true)
                printf '%s\n' "$logs_tail" >&2
                if [ "$svc" = "mongo" ] && printf '%s\n' "$logs_tail" | grep -qiE 'Permission denied|/run/secrets/mongo\.password'; then
                    data_local="$PROJECT_DIR/envs/data.local.env"
                    raw_sec=$(read_env_value "$data_local" "SECRETS_DIR")
                    if [ -n "$raw_sec" ]; then
                        sec_abs=$(resolve_secrets_dir "$PROJECT_DIR" "$raw_sec")
                        print_mongo_secret_perm_diag "$sec_abs/mongo.password"
                    fi
                fi
                exit 1
            fi
            if [ "$run_st" != "running" ] || { [ "$hlth_st" != "healthy" ] && [ "$hlth_st" != "none" ]; }; then
                all_ok=0
                detail="$detail $svc=$st"
            fi
        done
        if [ "$all_ok" -eq 1 ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf '等待公共项目 %s 健康超时（%ss）:%s\n' "$proj" "$timeout_sec" "$detail" >&2
            exit 1
        fi
        sleep 1
    done
}

verify_data_connectivity() {
    data_local="$PROJECT_DIR/envs/data.local.env"
    bind_host=$(read_env_value "$data_local" "DATA_BIND_HOST")
    mongo_port=$(read_env_value "$data_local" "MONGO_PUBLISH_PORT")
    redis_port=$(read_env_value "$data_local" "REDIS_PUBLISH_PORT")
    [ -n "$mongo_port" ] || mongo_port="27017"
    [ -n "$redis_port" ] || redis_port="6379"
    proj=$(group_project_name data)
    mongo_c=$(docker ps --filter "label=com.docker.compose.project=$proj" \
        --filter "label=com.docker.compose.service=mongo" --format '{{.Names}}' | head -n 1)
    redis_c=$(docker ps --filter "label=com.docker.compose.project=$proj" \
        --filter "label=com.docker.compose.service=redis" --format '{{.Names}}' | head -n 1)

    docker exec "$mongo_c" mongosh --quiet --eval '
        const admin = db.getSiblingDB("admin");
        const password = require("fs").readFileSync("/run/secrets/mongo.password", "utf8").replace(/[\r\n]+$/, "");
        const auth = admin.auth("root", password);
        quit((auth === 1 || auth.ok === 1) && admin.runCommand({ping: 1}).ok ? 0 : 1);
    ' >/dev/null
    docker exec "$redis_c" sh -ec '
        REDISCLI_AUTH=$(cat /run/secrets/redis.password)
        export REDISCLI_AUTH
        exec redis-cli ping
    ' | grep -qx PONG

    python3 - "$bind_host" "$mongo_port" "$redis_port" <<'PY'
import socket, sys
host, mport, rport = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
for name, port in (("MongoDB", mport), ("Redis", rport)):
    try:
        with socket.create_connection((host, port), timeout=3.0):
            pass
    except Exception as exc:
        sys.stderr.write(f"公共数据组 {name} 映射地址 {host}:{port} 不可达: {exc}\n")
        sys.exit(1)
PY
    printf '  [OK] data 组健康且连接验证通过（MongoDB=%s:%s, Redis=%s:%s）\n' \
        "$bind_host" "$mongo_port" "$bind_host" "$redis_port"
}

print_downstream_hints() {
    is_group_selected data || return 0
    data_local="$PROJECT_DIR/envs/data.local.env"
    bind_host=$(read_env_value "$data_local" "DATA_BIND_HOST")
    mongo_port=$(read_env_value "$data_local" "MONGO_PUBLISH_PORT")
    redis_port=$(read_env_value "$data_local" "REDIS_PUBLISH_PORT")
    raw_sec=$(read_env_value "$data_local" "SECRETS_DIR")
    [ -n "$mongo_port" ] || mongo_port="27017"
    [ -n "$redis_port" ] || redis_port="6379"
    sec_abs=$(resolve_secrets_dir "$PROJECT_DIR" "$raw_sec")

    printf '\n下游游戏仓接入参考：\n'
    printf '  1. 初始化下游凭证与本机配置模板（独立拷贝数据库凭证，并为本游戏独立生成 auth.secret / admin.secret）：\n'
    printf '       make -C server dev-init INFRA_SECRETS_DIR=%s\n' "$sec_abs"
    printf '  2. 按需核对 server/deploy/envs/dev.local.env 关键字段：\n'
    printf '       AREA_ID=<大区ID，例如 1 或 101>\n'
    if [ "$bind_host" = "127.0.0.1" ]; then
        printf '       MONGO_HOST=<macOS 填 host.docker.internal；Linux 不可直填 127.0.0.1，请改填宿主机私网或网桥 IP>\n'
        printf '       REDIS_HOST=<同 MONGO_HOST>\n'
    else
        printf '       MONGO_HOST=%s\n' "$bind_host"
        printf '       REDIS_HOST=%s\n' "$bind_host"
    fi
    printf '       MONGO_PORT=%s\n' "$mongo_port"
    printf '       MONGO_USERNAME=root\n'
    printf '       REDIS_PORT=%s\n' "$redis_port"
    printf '       GATE_WS_BIND_HOST=<单机直连填 127.0.0.1；共享开发填接入机可达私网 IP>\n'
    printf '       SECRETS_DIR=./secrets/local\n'
    if [ "$bind_host" = "127.0.0.1" ]; then
        printf '  提示: Linux 下游戏容器内 127.0.0.1 指向容器自身而非宿主机，单机/共享开发请在 data.local.env 绑定宿主机私网或 Docker 网桥 IP 并同步填入游戏 dev.local.env。\n'
    fi
}

prepare_ingress_home() {
    ing_local="$PROJECT_DIR/envs/ingress.local.env"
    ing_home=$(read_env_value "$ing_local" "INGRESS_HOME")
    require_abs_path "$ing_home" "INGRESS_HOME"
    proj=$(group_project_name ingress)
    running_c=$(docker ps --filter "label=com.docker.compose.project=$proj" --format '{{.ID}}' | head -n 1)

    action=$(python3 - "$ing_home" "$running_c" <<'PY'
from pathlib import Path
import sys

home = Path(sys.argv[1]).resolve()
has_running = bool(sys.argv[2].strip())
routes = home / "state" / "routes.json"
live_json = home / "live" / "apisix.json"
live_prom = home / "live" / "ssl_metrics.prom"

has_routes = routes.is_file()
has_live = live_json.is_file() and live_prom.is_file()

leftovers = []
if home.exists():
    if not home.is_dir():
        sys.stderr.write(f"错误: INGRESS_HOME 不是目录: {home}\n")
        sys.exit(2)
    for entry in sorted(home.iterdir()):
        if entry.name == "state" and entry.is_dir():
            for sub in sorted(entry.iterdir()):
                if sub.name != ".ctl.lock":
                    leftovers.append(f"state/{sub.name}")
        else:
            leftovers.append(entry.name)

if not has_routes and not leftovers and not has_running:
    print("init")
elif has_routes and not has_live and not has_running:
    print("resume_render")
elif has_routes and has_live:
    print("reuse")
elif not has_routes and (leftovers or has_running):
    sys.stderr.write(
        f"错误: 检测到 {home} 已有部署痕迹（leftovers={leftovers}, running={has_running}）"
        "但缺少 state/routes.json，拒绝初始化覆盖，请从备份恢复\n"
    )
    sys.exit(2)
else:
    sys.stderr.write(
        f"错误: {home} 存在 routes.json 但缺少 live/apisix.json，同时已有运行中实例，请人工核查后处理\n"
    )
    sys.exit(2)
PY
)
    case "$action" in
        init)
            ingress_ctl render --init
            ;;
        resume_render)
            ingress_ctl render
            ;;
        reuse)
            printf '  [REUSE] 复用已有公共接入目录 %s（保留既有名单、证书、hosts.list 与运行状态）\n' "$ing_home"
            ;;
    esac
}

finalize_ingress_up() {
    ing_local="$PROJECT_DIR/envs/ingress.local.env"
    ing_home=$(read_env_value "$ing_local" "INGRESS_HOME")
    require_abs_path "$ing_home" "INGRESS_HOME"
    ing_ca=$(read_env_value "$ing_local" "INGRESS_SSL_CAFILE")
    ing_node=$(read_env_value "$ing_local" "APISIX_NODE_NAME")
    [ -n "$ing_node" ] || ing_node="apisix-dev"

    proj=$(group_project_name ingress)
    wait_project_healthy "$proj" 60 apisix

    cname=$(docker ps --filter "label=com.docker.compose.project=$proj" \
        --filter "label=com.docker.compose.service=apisix" --format '{{.Names}}' | head -n 1)
    live_src=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/opt/apisix-live"}}{{.Source}}{{end}}{{end}}' "$cname")
    tls_map=$(docker port "$cname" 9443/tcp | head -n 1)
    hosts_path="$ing_home/state/hosts.list"
    if [ ! -f "$hosts_path" ]; then
        printf 'local name=%s live=%s container=%s tls=%s\n' "$ing_node" "$live_src" "$cname" "$tls_map" > "$hosts_path"
        printf '  [INIT] 已生成单机接入机清单: %s\n' "$hosts_path"
    fi
    INGRESS_HOME="$ing_home" INGRESS_SSL_CAFILE="$ing_ca" sh "$CTL_SH" status
    printf '  [OK] ingress 组健康且 status 核验通过（INGRESS_HOME=%s, WSS=%s）\n' "$ing_home" "$tls_map"
}

up_all() {
    check_all
    if is_group_selected data; then
        data_local="$PROJECT_DIR/envs/data.local.env"
        raw_sec=$(read_env_value "$data_local" "SECRETS_DIR")
        sec_abs=$(resolve_secrets_dir "$PROJECT_DIR" "$raw_sec")
        verify_mongo_secret_readable "$sec_abs/mongo.password"
        sh "$INFRA_ROOT/run.sh" --project-dir "$PROJECT_DIR" data up "$@"
        wait_project_healthy "$(group_project_name data)" 90 mongo redis
        verify_data_connectivity
    fi
    if is_group_selected ingress; then
        prepare_ingress_home
        sh "$INFRA_ROOT/run.sh" --project-dir "$PROJECT_DIR" ingress up "$@"
        finalize_ingress_up
    fi
    if is_group_selected monitor; then
        sh "$INFRA_ROOT/run.sh" --project-dir "$PROJECT_DIR" monitor up "$@"
        wait_project_healthy "$(group_project_name monitor)" 90 prometheus alertmanager loki grafana alloy
        mon_local="$PROJECT_DIR/envs/monitor.local.env"
        chost=$(read_env_value "$mon_local" "CENTER_BIND_HOST"); [ -n "$chost" ] || chost="127.0.0.1"
        gport=$(read_env_value "$mon_local" "GRAFANA_PORT"); [ -n "$gport" ] || gport="3000"
        pport=$(read_env_value "$mon_local" "PROMETHEUS_PORT"); [ -n "$pport" ] || pport="9090"
        lport=$(read_env_value "$mon_local" "LOKI_PORT"); [ -n "$lport" ] || lport="3100"
        printf '  [OK] monitor 组健康（Grafana=http://%s:%s, Prometheus=http://%s:%s, Loki=http://%s:%s）\n' \
            "$chost" "$gport" "$chost" "$pport" "$chost" "$lport"
    fi
    printf '公共设施启动并核验完成（组:%s）\n' "$SELECTED_GROUPS"
    print_downstream_hints
}

status_all() {
    overall_rc=0
    for grp in data ingress monitor; do
        is_group_selected "$grp" || continue
        proj=$(group_project_name "$grp")
        printf '=== infra group: %s (project=%s) ===\n' "$grp" "$proj"
        case "$grp" in
            data) svcs="mongo redis" ;;
            ingress) svcs="apisix" ;;
            monitor) svcs="prometheus alertmanager loki grafana alloy" ;;
        esac
        for svc in $svcs; do
            cid=$(docker ps -a --filter "label=com.docker.compose.project=$proj" \
                --filter "label=com.docker.compose.service=$svc" --format '{{.ID}}' | head -n 1)
            if [ -z "$cid" ]; then
                printf '  - %s: NOT_FOUND\n' "$svc"
                overall_rc=1
                continue
            fi
            cname=$(docker inspect -f '{{.Name}}' "$cid" | sed 's#^/##')
            st=$(docker inspect -f '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$cid")
            ports=$(docker port "$cid" 2>/dev/null | tr '\n' ' ' || true)
            printf '  - %s (%s): %s %s\n' "$svc" "$cname" "$st" "$ports"
            case "$st" in
                running/healthy|running/no-healthcheck) ;;
                *) overall_rc=1 ;;
            esac
        done
        if [ "$grp" = "ingress" ]; then
            ing_local="$PROJECT_DIR/envs/ingress.local.env"
            ing_home=$(read_env_value "$ing_local" "INGRESS_HOME")
            require_abs_path "$ing_home" "INGRESS_HOME"
            ing_ca=$(read_env_value "$ing_local" "INGRESS_SSL_CAFILE")
            if ! INGRESS_HOME="$ing_home" INGRESS_SSL_CAFILE="$ing_ca" sh "$CTL_SH" status; then
                overall_rc=1
            fi
        fi
    done
    return "$overall_rc"
}

stop_group() {
    target=${1:-}
    if [ -z "$target" ] || [ $# -ne 1 ]; then
        printf '用法: sh run.sh dev stop <data|ingress|monitor>（必须显式指定单个已管理组）\n' >&2
        exit 1
    fi
    case "$target" in
        data|ingress|monitor) ;;
        *)
            printf '未知公共组: %s（仅支持 data、ingress、monitor）\n' "$target" >&2
            exit 1
            ;;
    esac
    if ! is_group_selected "$target"; then
        printf '组 %s 不在本机 %s 的 INFRA_GROUPS（%s）管理范围内，拒绝操作\n' \
            "$target" "$DEV_LOCAL" "$raw_groups" >&2
        exit 1
    fi
    check_group_ownership "$target"
    sh "$INFRA_ROOT/run.sh" --project-dir "$PROJECT_DIR" "$target" stop
    printf '已停止公共组 %s（其余已管理组未受影响）\n' "$target"
}

case "$cmd" in
    check) check_all ;;
    up) up_all "$@" ;;
    status) status_all ;;
    stop) stop_group "$@" ;;
    *)
        printf '不支持的子命令: %s（可选: init | check | up | status | stop <group>）\n' "$cmd" >&2
        exit 1
        ;;
esac
