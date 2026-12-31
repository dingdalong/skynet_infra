#!/bin/sh
# 公共基础设施唯一部署入口（零子模块，支持可选 --project-dir 分离运行状态目录）：
# 用法：
#   开发环境公共组（data / ingress / monitor）：
#     sh run.sh [--project-dir <状态目录>] dev init [--groups <data[,ingress][,monitor]>]
#     sh run.sh [--project-dir <状态目录>] dev check
#     sh run.sh [--project-dir <状态目录>] dev up [docker compose up 附加参数...]
#     sh run.sh [--project-dir <状态目录>] dev status
#     sh run.sh [--project-dir <状态目录>] dev grant <APP_NAME> <AREA_ID>
#     sh run.sh [--project-dir <状态目录>] dev ingress <apisix-ctl 子命令...>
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
    printf '  sh run.sh [--project-dir <状态目录>] dev <init [--groups <data[,ingress][,monitor]>]|check|up|status|grant <app> <area>|ingress <cmd...>|stop <group>>\n' >&2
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

has_env_key_declared() {
    file=$1
    target_key=$2
    [ -f "$file" ] || return 1
    awk -v k="$target_key" '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        {
            idx = index($0, "=")
            if (idx > 0 && substr($0, 1, idx - 1) == k) { found = 1 }
        }
        END { exit(found ? 0 : 1) }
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

gen_hex_secret() {
    if ! command -v openssl >/dev/null 2>&1; then
        printf '错误: 缺少 openssl 命令，无法生成随机凭证\n' >&2
        exit 1
    fi
    val=$(openssl rand -hex 32)
    case "$val" in
        *[!0-9a-fA-F]*)
            printf '错误: openssl 生成的随机串格式异常\n' >&2
            exit 1
            ;;
    esac
    if [ "${#val}" -ne 64 ]; then
        printf '错误: openssl 生成的随机串长度异常（期望 64 字符 hex）\n' >&2
        exit 1
    fi
    printf '%s' "$val"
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
            printf '下一步: 请修改 %s（或由运维平台直接注入同名环境变量），填写 PROMETHEUS_REMOTE_WRITE_URL、LOKI_PUSH_URL、ALLOY_HOST_INSTANCE 后执行 check / up。\n' "$local_f"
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
                (umask 077 && python3 - "$INFRA_ROOT/envs/prod-monitor-center.local.env.example" "$tmp_lf" "$am_file" <<'PY'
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
                chmod 0600 "$tmp_lf")
                write_atomic_noclobber "$tmp_lf" "$local_f"
                printf '  [INIT] 已创建中心监控配置模板: %s (ALERTMANAGER_CONFIG_FILE=%s)\n' "$local_f" "$am_file"
            else
                printf '  [KEEP] 保留已有中心监控配置: %s\n' "$local_f"
            fi
            printf '生产角色 %s 初始化完成（状态目录=%s）\n' "$env" "$PROJECT_DIR"
            printf '下一步: 请修改 %s 中的 GRAFANA_ADMIN_PASSWORD（端口默认 0.0.0.0 交安全组控制），并将 %s 中的 "null" 接收器替换为真实告警通知渠道后再执行 check / up。\n' \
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
            printf '下一步: 请核对 %s 中的 APISIX_NODE_NAME 与 INGRESS_LIVE_DIR（须仓外绝对路径；端口默认 0.0.0.0:9080 交安全组仅放行 7 层 LB）后再执行 check / up。\n' "$local_f"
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

    # 清掉清单写死变量与 local.env 已声明变量，防止宿主机 shell 环境变量盖掉本地显式配置；
    # 未创建 local.env 时保留宿主机注入的环境变量（适配运维发布工具直接注入）。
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

    check_single_env() {
        env_dump=$(run_compose "$COMPOSE_PROJECT" config --environment)
        raw_img_prefix=$(printf '%s\n' "$env_dump" | sed -n 's/^IMAGE_PREFIX=//p' | tail -n 1 | tr -d '\r')
        if [ -n "$raw_img_prefix" ]; then
            case "$raw_img_prefix" in
                */) ;;
                *)
                    printf '错误: IMAGE_PREFIX 非空时必须以 / 结尾（例如 harbor.internal/infra/），当前值: %s\n' "$raw_img_prefix" >&2
                    exit 1
                    ;;
            esac
        fi
        if [ "$manifest_base" = "monitor" ] || [ "$manifest_base" = "prod-monitor-agent" ]; then
            raw_docker_root=$(printf '%s\n' "$env_dump" | sed -n 's/^DOCKER_DATA_ROOT=//p' | tail -n 1 | tr -d '\r')
            [ -z "$raw_docker_root" ] || require_abs_path "$raw_docker_root" "DOCKER_DATA_ROOT"
            raw_docker_sock=$(printf '%s\n' "$env_dump" | sed -n 's/^DOCKER_SOCK=//p' | tail -n 1 | tr -d '\r')
            [ -z "$raw_docker_sock" ] || require_abs_path "$raw_docker_sock" "DOCKER_SOCK"
        fi
        if [ "$manifest_base" = "ingress" ] || [ "$manifest_base" = "prod-apisix" ]; then
            if [ "$manifest_base" = "ingress" ]; then
                raw_ing_home=$(printf '%s\n' "$env_dump" | sed -n 's/^INGRESS_HOME=//p' | tail -n 1 | tr -d '\r')
                require_abs_path "$raw_ing_home" "INGRESS_HOME"
            else
                raw_live_dir=$(printf '%s\n' "$env_dump" | sed -n 's/^INGRESS_LIVE_DIR=//p' | tail -n 1 | tr -d '\r')
                require_abs_path "$raw_live_dir" "INGRESS_LIVE_DIR"
            fi
        fi

        rendered_json=$(run_compose "$COMPOSE_PROJECT" config --format json)
        printf '%s\n' "$rendered_json" | python3 -B "$INFRA_ROOT/tools/check_infra.py" \
            --infra-root "$INFRA_ROOT" --validate-compose "$env" "$manifest_base"

        # 核验所有 environment 型 secret 均已配置且非纯空白
        secret_vars=$(printf '%s\n' "$rendered_json" | python3 -B "$INFRA_ROOT/tools/check_infra.py" --list-secret-envs)
        for svar in $secret_vars; do
            sval=$(printf '%s\n' "$env_dump" | awk -v k="$svar" '
                { idx = index($0, "="); if (idx > 0 && substr($0, 1, idx - 1) == k) { v = substr($0, idx + 1); sub(/\r$/, "", v); out = v } }
                END { print out }
            ')
            if [ -z "$(printf '%s' "$sval" | tr -d ' \t\r\n')" ]; then
                printf '错误: 缺少或为空的密钥环境变量: %s\n' "$svar" >&2
                exit 1
            fi
        done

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
# 二、开发环境公共组一键管理模式（dev init / check / up / status / grant / ingress / stop <group>）
# ==============================================================================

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
    data_local="$PROJECT_DIR/envs/data.local.env"
    if is_group_selected data; then
        check_regular_or_missing "$data_local" "data.local.env"
        if [ -f "$data_local" ]; then
            cur_mpw=$(read_env_value "$data_local" "MONGO_PASSWORD")
            cur_rpw=$(read_env_value "$data_local" "REDIS_PASSWORD")
            if has_env_key_declared "$data_local" "MONGO_PASSWORD" && [ -z "$(printf '%s' "$cur_mpw" | tr -d ' \t\r\n')" ]; then
                printf '错误: %s 中 MONGO_PASSWORD 为空（拒绝覆盖或继续，请人工核查后处理）\n' "$data_local" >&2
                exit 1
            fi
            if has_env_key_declared "$data_local" "REDIS_PASSWORD" && [ -z "$(printf '%s' "$cur_rpw" | tr -d ' \t\r\n')" ]; then
                printf '错误: %s 中 REDIS_PASSWORD 为空（拒绝覆盖或继续，请人工核查后处理）\n' "$data_local" >&2
                exit 1
            fi
            [ -n "$cur_mpw" ] || need_gen_mongo=1
            [ -n "$cur_rpw" ] || need_gen_redis=1
        else
            need_gen_mongo=1
            need_gen_redis=1
        fi

        query_data_history_strict

        if [ "$need_gen_mongo" -eq 1 ] || [ "$need_gen_redis" -eq 1 ]; then
            if [ -n "$DATA_HIST_CONTAINERS" ] || [ -n "$DATA_HIST_VOLUMES" ]; then
                printf '错误: 检测到已存在的 %s 历史容器或数据卷，但 data.local.env 缺少数据库凭证，拒绝生成新密码（防止与已有 MongoDB/Redis 数据卷认证失败）：\n' \
                    "$(group_project_name data)" >&2
                if [ -n "$DATA_HIST_CONTAINERS" ]; then
                    printf '  历史容器:\n%s\n' "$DATA_HIST_CONTAINERS" >&2
                fi
                if [ -n "$DATA_HIST_VOLUMES" ]; then
                    printf '  历史数据卷:\n%s\n' "$DATA_HIST_VOLUMES" >&2
                fi
                printf '  处理方式: 请恢复原始 MONGO_PASSWORD / REDIS_PASSWORD；若确认可丢弃历史开发数据，请先清理对应容器与数据卷后再执行 dev init。\n' >&2
                exit 1
            fi
        fi
    fi

    if [ ! -f "$DEV_LOCAL" ]; then
        tmp_dl="$PROJECT_DIR/.dev.local.env.tmp.$$"
        printf 'INFRA_GROUPS=%s\n' "$SELECTED_GROUPS_CSV" > "$tmp_dl"
        write_atomic_noclobber "$tmp_dl" "$DEV_LOCAL"
        printf '  [INIT] 已创建公共组选择配置: %s (INFRA_GROUPS=%s)\n' "$DEV_LOCAL" "$SELECTED_GROUPS_CSV"
    else
        printf '  [KEEP] 保留已有公共组选择配置: %s (INFRA_GROUPS=%s)\n' "$DEV_LOCAL" "$SELECTED_GROUPS_CSV"
    fi

    project_outside_repo=$(python3 - "$INFRA_ROOT" "$PROJECT_DIR" <<'PY'
from pathlib import Path
import sys
repo = Path(sys.argv[1]).resolve()
proj = Path(sys.argv[2]).resolve()
print("0" if (proj == repo or repo in proj.parents) else "1")
PY
)

    mkdir -p "$PROJECT_DIR/envs"
    for grp in data ingress monitor; do
        is_group_selected "$grp" || continue
        local_f="$PROJECT_DIR/envs/$grp.local.env"
        if [ "$grp" = "data" ]; then
            if [ ! -f "$local_f" ]; then
                new_mpw=$(gen_hex_secret)
                new_rpw=$(gen_hex_secret)
                tmp_lf="$PROJECT_DIR/envs/.data.local.env.tmp.$$"
                (
                    umask 077
                    python3 - "$INFRA_ROOT/envs/data.local.env.example" "$tmp_lf" "$new_mpw" "$new_rpw" <<'PY'
import sys
src, dst, mpw, rpw = sys.argv[1:5]
out = []
wrote_m = False
wrote_r = False
with open(src, "r", encoding="utf-8") as fh:
    for line in fh:
        if line.startswith("# MONGO_PASSWORD=") or line.startswith("MONGO_PASSWORD="):
            out.append(f"MONGO_PASSWORD={mpw}\n")
            wrote_m = True
        elif line.startswith("# REDIS_PASSWORD=") or line.startswith("REDIS_PASSWORD="):
            out.append(f"REDIS_PASSWORD={rpw}\n")
            wrote_r = True
        else:
            out.append(line)
if not wrote_m:
    out.append(f"MONGO_PASSWORD={mpw}\n")
if not wrote_r:
    out.append(f"REDIS_PASSWORD={rpw}\n")
with open(dst, "w", encoding="utf-8", newline="\n") as fh:
    fh.writelines(out)
PY
                    chmod 0600 "$tmp_lf"
                )
                write_atomic_noclobber "$tmp_lf" "$local_f"
                printf '  [INIT] 已创建数据组配置与随机凭证（0600）: %s\n' "$local_f"
            elif [ "$need_gen_mongo" -eq 1 ] || [ "$need_gen_redis" -eq 1 ]; then
                add_mpw=""
                add_rpw=""
                [ "$need_gen_mongo" -eq 0 ] || add_mpw=$(gen_hex_secret)
                [ "$need_gen_redis" -eq 0 ] || add_rpw=$(gen_hex_secret)
                tmp_lf="$PROJECT_DIR/envs/.data.local.env.tmp.$$"
                (
                    umask 077
                    cat "$local_f" > "$tmp_lf"
                    if [ -s "$tmp_lf" ] && [ -n "$(tail -c 1 "$tmp_lf")" ]; then
                        printf '\n' >> "$tmp_lf"
                    fi
                    [ -z "$add_mpw" ] || printf 'MONGO_PASSWORD=%s\n' "$add_mpw" >> "$tmp_lf"
                    [ -z "$add_rpw" ] || printf 'REDIS_PASSWORD=%s\n' "$add_rpw" >> "$tmp_lf"
                    chmod 0600 "$tmp_lf"
                )
                mv -f "$tmp_lf" "$local_f"
                printf '  [INIT] 已补齐缺失的数据组随机凭证（0600）: %s\n' "$local_f"
            else
                printf '  [KEEP] 保留已有数据组配置与凭证: %s\n' "$local_f"
            fi
            continue
        fi

        if [ ! -f "$local_f" ]; then
            tmp_lf="$PROJECT_DIR/envs/.$grp.local.env.tmp.$$"
            (
                umask 077
                exec > "$tmp_lf"
                if [ "$grp" = monitor ]; then
                    grafana_pw=$(gen_hex_secret)
                    sed "s/^GRAFANA_ADMIN_PASSWORD=.*/GRAFANA_ADMIN_PASSWORD=$grafana_pw/" "$INFRA_ROOT/envs/monitor.local.env.example"
                elif [ "$grp" = ingress ] && [ "$project_outside_repo" = 1 ]; then
                    awk -v home="$PROJECT_DIR/ingress" '/^INGRESS_HOME=/ { $0="INGRESS_HOME=" home } 1' "$INFRA_ROOT/envs/ingress.local.env.example"
                else
                    cat "$INFRA_ROOT/envs/$grp.local.env.example"
                fi
            )
            write_atomic_noclobber "$tmp_lf" "$local_f"
            printf '  [INIT] 已创建组配置模板: %s\n' "$local_f"
        else
            printf '  [KEEP] 保留已有组配置: %s\n' "$local_f"
        fi
    done

    printf '公共设施初始化完成（状态目录=%s, 组:%s）\n' "$PROJECT_DIR" "$SELECTED_GROUPS"
    if is_group_selected ingress && [ "$project_outside_repo" != "1" ]; then
        printf '提示: 当前状态目录位于仓库目录内，请修改 %s/envs/ingress.local.env 中的 INGRESS_HOME 为仓外可写绝对路径。\n' "$PROJECT_DIR"
    fi
    if [ "$PROJECT_DIR" = "$INFRA_ROOT" ]; then
        printf '下一步: 按需核对 envs/*.local.env 后执行:\n  sh run.sh dev check && sh run.sh dev up\n'
    else
        printf '下一步: 按需核对 %s/envs/*.local.env 后执行:\n  sh run.sh --project-dir %s dev check && sh run.sh --project-dir %s dev up\n' \
            "$PROJECT_DIR" "$PROJECT_DIR" "$PROJECT_DIR"
    fi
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

    if [ -n "$cli_groups" ]; then set -- --groups "$cli_groups"; fi
    dev_locked init "$@"
}

dev_locked() {
    exec python3 - "$PROJECT_DIR" "$0" "$@" <<'PY'
import fcntl, hashlib, os, subprocess, sys

project_dir, script_path = sys.argv[1:3]
digest = hashlib.sha256(os.path.realpath(project_dir).encode("utf-8")).hexdigest()[:16]
lock_path = f"/tmp/skynet-infra-init-{digest}.lock"
fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
try:
    fcntl.flock(fd, fcntl.LOCK_EX)
    env = os.environ.copy()
    env["_SKYNET_INFRA_INIT_LOCKED"] = "1"
    cmd = ["sh", script_path, "--project-dir", project_dir, "dev", *sys.argv[3:]]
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
    if [ -z "$ing_home" ]; then
        printf '%s 缺少 INGRESS_HOME\n' "$ing_local" >&2
        exit 1
    fi
    require_abs_path "$ing_home" "INGRESS_HOME"
    INGRESS_HOME="$ing_home" sh "$CTL_SH" "$@"
}

write_grant_env() {
    out_file=$1
    # 仅交付当前 grant 的项目、区号和业务账号，游戏机监听地址由下游决定。
    data_local="$PROJECT_DIR/envs/data.local.env"
    bind_host=$(read_env_value "$data_local" "DATA_BIND_HOST")
    [ -n "$bind_host" ] || bind_host="127.0.0.1"
    adv_host=$(read_env_value "$data_local" "DATA_ADVERTISE_HOST")
    [ -n "$adv_host" ] || adv_host="${DATA_ADVERTISE_HOST:-}"
    mongo_port=$(read_env_value "$data_local" "MONGO_PUBLISH_PORT")
    redis_port=$(read_env_value "$data_local" "REDIS_PUBLISH_PORT")
    [ -n "$mongo_port" ] || mongo_port="27017"
    [ -n "$redis_port" ] || redis_port="6379"

    game_data_host=""
    GRANT_HOST_WARN=""
    if [ -n "$adv_host" ]; then
        case "$adv_host" in
            0.0.0.0|*[[:space:]]*)
                printf '错误: DATA_ADVERTISE_HOST 不能为 0.0.0.0 或含空白: %s\n' "$adv_host" >&2
                exit 1
                ;;
            127.*)
                if [ "$(uname -s)" != Darwin ]; then
                    printf '错误: Linux 下 DATA_ADVERTISE_HOST 不能为回环地址 %s（游戏容器无法访问宿主机回环）\n' "$adv_host" >&2
                    exit 1
                fi
                game_data_host="$adv_host"
                ;;
            *)
                game_data_host="$adv_host"
                ;;
        esac
    else
        case "$bind_host" in
            127.0.0.1)
                if [ "$(uname -s)" = Darwin ]; then
                    game_data_host="host.docker.internal"
                else
                    GRANT_HOST_WARN="Linux 下 DATA_BIND_HOST=127.0.0.1 对普通网桥游戏容器不可达，授权文件未写入 MONGO_HOST/REDIS_HOST；请改为私网/网桥 IP 或 0.0.0.0 + DATA_ADVERTISE_HOST 后重跑 dev up 与 dev grant。"
                fi
                ;;
            0.0.0.0)
                if [ "$(uname -s)" = Darwin ]; then
                    game_data_host="host.docker.internal"
                else
                    GRANT_HOST_WARN="Linux 监听 DATA_BIND_HOST=0.0.0.0 且未配置 DATA_ADVERTISE_HOST，授权文件未写入 MONGO_HOST/REDIS_HOST；请在 envs/data.local.env 配置 DATA_ADVERTISE_HOST=<私网IP> 后重跑 dev grant，或交付前手动补齐连接地址。"
                fi
                ;;
            *)
                game_data_host="$bind_host"
                ;;
        esac
    fi
    tmp_env="${out_file}.tmp.$$"
    (
        umask 077
        {
            printf '# 由 skynet_infra 自动生成的下游游戏接入环境变量（0600，严禁入仓）\n'
            printf 'APP_NAME=%s\n' "$app_name"
            printf 'AREA_ID=%s\n' "$area_id"
            if [ -n "$game_data_host" ]; then
                printf 'MONGO_HOST=%s\n' "$game_data_host"
            else
                printf '# MONGO_HOST=\n'
            fi
            printf 'MONGO_PORT=%s\n' "$mongo_port"
            printf 'MONGO_USERNAME=%s\n' "$account"
            printf 'MONGO_PASSWORD=%s\n' "$mongo_user_pw"
            if [ -n "$game_data_host" ]; then
                printf 'REDIS_HOST=%s\n' "$game_data_host"
            else
                printf '# REDIS_HOST=\n'
            fi
            printf 'REDIS_PORT=%s\n' "$redis_port"
            printf 'REDIS_USERNAME=%s\n' "$account"
            printf 'REDIS_PASSWORD=%s\n' "$redis_user_pw"
        } > "$tmp_env"
        chmod 0600 "$tmp_env"
    )
    mv -f "$tmp_env" "$out_file"
}

grant_app_area() {
    if [ $# -ne 2 ]; then
        printf '用法: sh run.sh [--project-dir <状态目录>] dev grant <APP_NAME> <AREA_ID>\n' >&2
        exit 1
    fi
    app_name=$1
    area_id=$2

    if ! is_group_selected data; then
        printf '错误: 当前环境未启用 data 组（INFRA_GROUPS=%s），无法签发数据库/Redis 账号\n' "$raw_groups" >&2
        exit 1
    fi
    check_group_ownership data

    case "$app_name" in
        skynet_game|skynet_app)
            printf '错误: 禁止为保留占位名 %s 签发账号，请先确定专属 APP_NAME\n' "$app_name" >&2
            exit 1
            ;;
        [a-z]*)
            case "$app_name" in
                *[!a-z0-9_]*)
                    printf '错误: APP_NAME 仅允许小写字母、数字与下划线且以小写字母开头: %s\n' "$app_name" >&2
                    exit 1
                    ;;
            esac
            if [ "${#app_name}" -gt 32 ]; then
                printf '错误: APP_NAME 长度不能超过 32: %s\n' "$app_name" >&2
                exit 1
            fi
            ;;
        *)
            printf '错误: APP_NAME 必须是 1..32 位小写字母/数字/下划线且以小写字母开头: %s\n' "$app_name" >&2
            exit 1
            ;;
    esac
    case "$area_id" in
        ''|0*|*[!0-9]*)
            printf '错误: AREA_ID 必须是无前导零正整数: %s\n' "$area_id" >&2
            exit 1
            ;;
    esac

    proj=$(group_project_name data)
    mongo_c=$(docker ps --filter "label=com.docker.compose.project=$proj" \
        --filter "label=com.docker.compose.service=mongo" --format '{{.Names}}' | head -n 1)
    redis_c=$(docker ps --filter "label=com.docker.compose.project=$proj" \
        --filter "label=com.docker.compose.service=redis" --format '{{.Names}}' | head -n 1)
    if [ -z "$mongo_c" ] || [ -z "$redis_c" ]; then
        printf '错误: 公共数据组未运行，请先执行 dev up 启动 data 组后再执行 dev grant\n' >&2
        exit 1
    fi

    db_name="${app_name}_${area_id}"
    account="app_${app_name}_${area_id}"
    grants_root="$PROJECT_DIR/grants"
    grant_file="$grants_root/${db_name}.env"
    if [ -L "$grants_root" ] || { [ -e "$grants_root" ] && [ ! -d "$grants_root" ]; }; then
        printf '错误: grants 路径不是普通目录: %s\n' "$grants_root" >&2
        exit 1
    fi
    check_regular_or_missing "$grant_file" "$grant_file"
    if [ ! -d "$grants_root" ]; then
        (umask 077 && mkdir -p "$grants_root")
        chmod 0700 "$grants_root"
    fi

    pending="$grant_file.pending"
    check_regular_or_missing "$pending" "$pending"
    source_file="$grant_file"
    if [ ! -f "$grant_file" ] && [ -f "$pending" ]; then source_file=$pending; fi

    # 先原子保留本次签发的随机密码。中途失败可用同一文件重试，不轮换已部署账号。
    if [ -f "$source_file" ]; then
        mongo_user_pw=$(read_env_value "$source_file" MONGO_PASSWORD)
        redis_user_pw=$(read_env_value "$source_file" REDIS_PASSWORD)
        if [ -z "$mongo_user_pw" ] || [ -z "$redis_user_pw" ] ||
            [ "$(read_env_value "$source_file" MONGO_USERNAME)" != "$account" ] ||
            [ "$(read_env_value "$source_file" REDIS_USERNAME)" != "$account" ] ||
            [ "$(read_env_value "$source_file" AREA_ID)" != "$area_id" ]; then
            printf '错误: 大区凭证缺失或归属不符，请恢复原文件 %s\n' "$source_file" >&2
            exit 1
        fi
    else
        mongo_user_pw=$(gen_hex_secret)
        redis_user_pw=$(gen_hex_secret)
    fi
    write_grant_env "$pending"

    # MongoDB 只授予本库读写和建索引、清库所需权限，不授予用户管理权。
    GRANT_PASS="$mongo_user_pw" docker exec -e GRANT_USER="$account" -e GRANT_PASS -e GRANT_DB="$db_name" \
        "$mongo_c" mongosh --quiet --eval '
        const fs = require("fs");
        const rootPw = fs.readFileSync("/run/secrets/mongo.password", "utf8").replace(/[\r\n]+$/, "");
        const admin = db.getSiblingDB("admin");
        const rootAuth = admin.auth("root", rootPw);
        if (!(rootAuth === 1 || rootAuth.ok === 1)) {
            throw new Error("root auth failed");
        }
        const user = process.env.GRANT_USER;
        const pwd = process.env.GRANT_PASS;
        const targetDb = process.env.GRANT_DB;
        const roles = ["readWrite", "dbAdmin"].map(role => ({role, db: targetDb}));
        if (admin.getUser(user)) {
            // 验证原密码后才能同步权限，丢失 grant 时禁止静默重置密码。
            const verify = new Mongo().getDB("admin").auth(user, pwd);
            if (!(verify === 1 || verify.ok === 1)) throw new Error("restore original grant");
            admin.updateUser(user, { roles });
        } else {
            admin.createUser({ user, pwd, roles });
        }
        admin.logout();
        const userAuth = admin.auth(user, pwd);
        if (!(userAuth === 1 || userAuth.ok === 1)) {
            throw new Error("granted user auth verification failed");
        }
        if (!db.getSiblingDB(targetDb).runCommand({ ping: 1 }).ok) {
            throw new Error("granted user ping failed");
        }
    ' >/dev/null

    # 2. Redis 7.2: 创建/同步仅限 <APP_NAME>_<AREA_ID>:* 前缀的持久化 ACL 账号
    GRANT_PASS="$redis_user_pw" docker exec -e GRANT_USER="$account" -e GRANT_PASS -e GRANT_PREFIX="${db_name}:*" \
        "$redis_c" sh -ec '
        REDISCLI_AUTH=$(tr -d "\r\n" < /run/secrets/redis.password)
        export REDISCLI_AUTH
        users=$(redis-cli -e ACL USERS)
        if printf "%s\n" "$users" | grep -Fxq "$GRANT_USER"; then
            REDISCLI_AUTH="$GRANT_PASS" redis-cli -e --user "$GRANT_USER" ping | grep -qx PONG
        fi
        redis-cli -e ACL SETUSER "$GRANT_USER" reset on ">${GRANT_PASS}" "~${GRANT_PREFIX}" \
            +@string +@hash +@set +@sortedset -@dangerous +ping +select +eval \
            +del +exists +expire +pexpire +ttl +pttl +scan +unlink >/dev/null
        redis-cli -e ACL SAVE >/dev/null
        REDISCLI_AUTH="$GRANT_PASS" redis-cli -e --user "$GRANT_USER" ping | grep -qx PONG
    '

    mv -f "$pending" "$grant_file"
    printf '已为项目 %s 大区 %s 签发独立最小权限数据库/Redis 账号（隔离边界=%s）：\n' "$app_name" "$area_id" "$db_name"
    printf '  接入变量文件:   %s（0600）\n' "$grant_file"
    printf '  MongoDB 账号:   %s (authdb=admin, readWrite + dbAdmin on %s)\n' "$account" "$db_name"
    printf '  Redis ACL 账号: %s (仅限前缀 %s:*，禁 FLUSHALL 等危险命令)\n' "$account" "$db_name"
    if [ -n "${GRANT_HOST_WARN:-}" ]; then
        printf '  [WARN] %s\n' "$GRANT_HOST_WARN"
    fi
    printf '下一步（在该大区独立的本地游戏仓库目录中执行）：\n'
    printf '  make -C server dev-init INFRA_ENV=%s\n' "$grant_file"
}

# 单机开发只需项目名和区号，避免手工复制其他大区的 IP。
local_gate() {
    if [ "$#" -ne 3 ] || ! printf '%s/%s\n' "$2" "$3" | grep -Eq '^[a-z][a-z0-9_]{0,31}/[1-9][0-9]*$'; then
        echo '用法: dev ingress local-add|local-remove <APP_NAME> <AREA_ID>' >&2
        exit 1
    fi
    proj="dev-$(printf '%s' "$2" | tr '_' '-')-$3"
    net="${proj}_default"
    proxy=$(docker ps -q --filter label=com.docker.compose.project=skynet-infra-dev-ingress --filter label=com.docker.compose.service=apisix)
    gate=$(docker ps -q --filter "label=com.docker.compose.project=$proj" --filter label=com.docker.compose.service=gate --filter "label=skynet.node=$2-$3-gate")
    if [ -z "$proxy" ] || [ -z "$gate" ]; then
        echo "请先启动本机 APISIX 和 $proj 的 gate" >&2
        exit 1
    fi
    network_ip="{{with index .NetworkSettings.Networks \"$net\"}}{{.IPAddress}}{{end}}"
    ip=$(docker inspect -f "$network_ip" "$gate")
    [ -n "$ip" ] || { echo "Gate 不在 $net 内" >&2; exit 1; }
    attached=$(docker inspect -f "$network_ip" "$proxy")
    if [ "$1" = local-add ]; then
        [ -n "$attached" ] || docker network connect "$net" "$proxy"
        ingress_ctl gate-add "$2" "$3" gate "$ip:19100"
    else
        ingress_ctl gate-remove "$2" "$3" gate "$ip:19100"
        [ -z "$attached" ] || docker network disconnect "$net" "$proxy"
    fi
}

dev_ingress_cmd() {
    if ! is_group_selected ingress; then
        printf '错误: 当前环境未启用 ingress 组（INFRA_GROUPS=%s）\n' "$raw_groups" >&2
        exit 1
    fi
    if [ $# -lt 1 ]; then
        printf '用法: sh run.sh [--project-dir <状态目录>] dev ingress <local-add|local-remove|gate-add|gate-move|gate-remove|apply|status|render ...>\n' >&2
        exit 1
    fi
    check_group_ownership ingress
    case "$1" in
        local-add|local-remove) local_gate "$@" ;;
        *) ingress_ctl "$@" ;;
    esac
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
                docker logs --tail 30 "$cid" >&2 || true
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
    [ -n "$bind_host" ] || bind_host="127.0.0.1"
    probe_host="$bind_host"
    [ "$probe_host" != "0.0.0.0" ] || probe_host="127.0.0.1"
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

    python3 - "$probe_host" "$mongo_port" "$redis_port" <<'PY'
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
    proj_flag=""
    if [ "$PROJECT_DIR" != "$INFRA_ROOT" ]; then
        proj_flag="--project-dir $PROJECT_DIR "
    fi
    if is_group_selected data; then
        printf '\n下游游戏仓接入参考（建议每个物理大区对应 1 个独立本地游戏仓库目录）：\n'
        printf '  1) 在本仓签发大区账号: sh run.sh %sdev grant <APP_NAME> <AREA_ID>\n' "$proj_flag"
        printf '  2) 在对应游戏仓库执行: make -C server dev-init INFRA_ENV=%s/grants/<APP_NAME>_<AREA_ID>.env\n' "$PROJECT_DIR"
    fi
    if is_group_selected ingress; then
        printf '\n公共接入层（APISIX 内网 HTTP/WS 9080）快捷管理：\n'
        printf '  登记私网 Gate: sh run.sh %sdev ingress gate-add <APP_NAME> <AREA_ID> gate <私网ip:port>\n' "$proj_flag"
        printf '  单机联调: sh run.sh %sdev ingress local-add <APP_NAME> <AREA_ID>（下线前用 local-remove）\n' "$proj_flag"
    fi
    if is_group_selected monitor; then
        mon_local="$PROJECT_DIR/envs/monitor.local.env"
        chost=$(read_env_value "$mon_local" "CENTER_BIND_HOST"); [ -n "$chost" ] || chost="127.0.0.1"
        [ "$chost" != "0.0.0.0" ] || chost="127.0.0.1"
        gport=$(read_env_value "$mon_local" "GRAFANA_PORT"); [ -n "$gport" ] || gport="3000"
        printf '\n监控入口（按 App / Area 下拉筛选多项目与多大区）：\n'
        printf '  Grafana: http://%s:%s  账号=admin  密码见 %s (GRAFANA_ADMIN_PASSWORD)\n' "$chost" "$gport" "$mon_local"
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

has_routes = routes.is_file()
has_live = live_json.is_file()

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
            printf '  [REUSE] 复用已有公共接入目录 %s（保留既有名单、hosts.list 与运行状态）\n' "$ing_home"
            ;;
    esac
}

finalize_ingress_up() {
    ing_local="$PROJECT_DIR/envs/ingress.local.env"
    ing_home=$(read_env_value "$ing_local" "INGRESS_HOME")
    require_abs_path "$ing_home" "INGRESS_HOME"
    ing_node=$(read_env_value "$ing_local" "APISIX_NODE_NAME")
    [ -n "$ing_node" ] || ing_node="apisix-dev"

    proj=$(group_project_name ingress)
    wait_project_healthy "$proj" 60 apisix

    cname=$(docker ps --filter "label=com.docker.compose.project=$proj" \
        --filter "label=com.docker.compose.service=apisix" --format '{{.Names}}' | head -n 1)
    live_src=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/opt/apisix-live"}}{{.Source}}{{end}}{{end}}' "$cname")
    ws_map=$(docker port "$cname" 9080/tcp | head -n 1)
    hosts_path="$ing_home/state/hosts.list"
    if [ ! -f "$hosts_path" ]; then
        printf 'local name=%s live=%s container=%s\n' "$ing_node" "$live_src" "$cname" > "$hosts_path"
        printf '  [INIT] 已生成单机接入机清单: %s\n' "$hosts_path"
    fi
    INGRESS_HOME="$ing_home" sh "$CTL_SH" status
    printf '  [OK] ingress 组健康且 status 核验通过（INGRESS_HOME=%s, WS=%s）\n' "$ing_home" "$ws_map"
}

up_all() {
    check_all
    if is_group_selected data; then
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
        [ "$chost" != "0.0.0.0" ] || chost="127.0.0.1"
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
            if ! INGRESS_HOME="$ing_home" sh "$CTL_SH" status; then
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
    grant)
        if [ "${_SKYNET_INFRA_INIT_LOCKED:-0}" != 1 ]; then dev_locked grant "$@"; fi
        grant_app_area "$@" ;;
    ingress) dev_ingress_cmd "$@" ;;
    stop) stop_group "$@" ;;
    *)
        printf '不支持的子命令: %s（可选: init | check | up | status | grant | ingress | stop <group>）\n' "$cmd" >&2
        exit 1
        ;;
esac
