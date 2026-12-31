#!/bin/sh
# skynet_infra 全部 6 份清单命名/端口守卫、环境变量密钥、0.0.0.0/100.64 绑定放行、
# 外部 --project-dir 挂载归属、纯环境变量运行与 dev/prod init fail-closed 状态机验收。
set -eu

SCRIPT_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
INFRA_ROOT=$(CDPATH= cd -P "$SCRIPT_DIR/.." && pwd)
RUN_SH="$INFRA_ROOT/run.sh"

TMP_ROOT=$(CDPATH= cd -P "$(mktemp -d)" && pwd)
cleanup() {
    rc=$?
    chmod -R u+w "$TMP_ROOT" 2>/dev/null || true
    rm -rf "$TMP_ROOT"
    exit "$rc"
}
trap cleanup EXIT INT TERM

assert_fail() {
    desc=$1
    shift
    if "$@" >/dev/null 2>&1; then
        printf '断言失败：%s\n' "$desc" >&2
        exit 1
    fi
}

# 日常门禁只渲染真实 Compose 配置，不读写主机同名项目。归属冲突在第 7 节显式模拟。
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER
OWN_MOCK_BIN="$TMP_ROOT/own_mock_bin"
OWN_TRACE="$TMP_ROOT/own_compose_trace"
mkdir -p "$OWN_MOCK_BIN"
export OWN_TRACE
cat > "$OWN_MOCK_BIN/docker" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "ps" ]; then
    if [ "${MOCK_OWN_DOCKER_FAIL:-0}" = "1" ]; then
        echo "Cannot connect to Docker daemon" >&2
        exit 1
    fi
    if [ -n "${MOCK_OWN_WD:-}" ]; then
        printf '%s\n' "$MOCK_OWN_WD"
    fi
    exit 0
fi
if [ "${1:-}" = "compose" ]; then
    case "$*" in
        *" config"*) exec "$REAL_DOCKER" "$@" ;;
    esac
    printf 'COMPOSE_CALLED:%s\n' "$*" >> "$OWN_TRACE"
    exit 0
fi
exec "$REAL_DOCKER" "$@"
EOF
chmod +x "$OWN_MOCK_BIN/docker"

export PATH="$OWN_MOCK_BIN:$PATH"

RO_PROG="$TMP_ROOT/skynet_infra-v0.3.0"
RW_PROG="$TMP_ROOT/rw_infra_prog"
STATE_DIR="$TMP_ROOT/state_dir"
mkdir -p "$RO_PROG" "$RW_PROG" "$STATE_DIR/envs" "$TMP_ROOT/ingress-live"
for item in run.sh dev.local.env.example envs stacks ingress monitoring tools; do
    cp -R "$INFRA_ROOT/$item" "$RO_PROG/"
    cp -R "$INFRA_ROOT/$item" "$RW_PROG/"
done
chmod -R a-w "$RO_PROG"

cp "$INFRA_ROOT/monitoring/alertmanager/alertmanager.yml" "$STATE_DIR/prod-alertmanager.yml"

# 1. 端口与绑定红线：允许 0.0.0.0（默认交云安全组）与 100.64/10 云内网；仍拒公网 IP、前导零与 IPv6；严禁映射 apisix 9090/9091/9092/9180
for ok_ip in "0.0.0.0" "100.64.1.10" "10.0.0.11" "127.0.0.1"; do
    cat > "$STATE_DIR/envs/prod-apisix-1.local.env" <<EOF
APISIX_NODE_NAME=apisix_1
APISIX_PROXY_BIND_HOST=$ok_ip
INGRESS_LIVE_DIR=$TMP_ROOT/ingress-live
EOF
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 check >/dev/null
done

for bad_ip in "1.2.3.4" "010.0.0.4" "::"; do
    cat > "$STATE_DIR/envs/prod-apisix-99.local.env" <<EOF
APISIX_NODE_NAME=apisix_guard_99
APISIX_PROXY_BIND_HOST=$bad_ip
INGRESS_LIVE_DIR=$TMP_ROOT/ingress-live
EOF
    assert_fail "prod-apisix 应拒绝非法绑定 $bad_ip" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-99 check
    assert_fail "prod-apisix up 应拒绝非法绑定 $bad_ip" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-99 up --pull never
    test ! -s "$OWN_TRACE"

    cat > "$STATE_DIR/envs/data.local.env" <<EOF
DATA_BIND_HOST=$bad_ip
MONGO_PASSWORD=guard-mongo-pw
REDIS_PASSWORD=guard-redis-pw
EOF
    assert_fail "data 应拒绝非法绑定 $bad_ip" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" data check

    cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<EOF
CENTER_BIND_HOST=$bad_ip
GRAFANA_ADMIN_PASSWORD=check-pw
ALERTMANAGER_CONFIG_FILE=$STATE_DIR/prod-alertmanager.yml
EOF
    assert_fail "prod-monitor-center 应拒绝非法绑定 $bad_ip" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check
done

# 1b. 禁止映射 apisix 内部端口 9090/9091/9092/9180
for bad_port in 9090 9091 9092 9180; do
    cat > "$RW_PROG/stacks/tmp-apisix-$bad_port.yaml" <<EOF
services:
  apisix:
    ports:
      - "127.0.0.1:$bad_port:$bad_port"
EOF
    cat > "$RW_PROG/envs/ingress-bad$bad_port.env" <<EOF
COMPOSE_FILE=stacks/apisix.yaml:stacks/tmp-apisix-$bad_port.yaml
STACK_ID=bad$bad_port
APISIX_NODE_NAME=bad$bad_port
APISIX_PROXY_BIND_HOST=127.0.0.1
INGRESS_LIVE_DIR=$TMP_ROOT/ingress-live
EOF
    assert_fail "apisix 严禁映射内部端口 $bad_port" \
        sh "$RW_PROG/run.sh" --project-dir "$STATE_DIR" "ingress-bad$bad_port" check
done

# 1c. INGRESS_LIVE_DIR 落在程序仓库目录内或使用相对路径必须被 check 拒绝
cat > "$STATE_DIR/envs/prod-apisix-99.local.env" <<EOF
APISIX_NODE_NAME=apisix_in_repo
INGRESS_LIVE_DIR=$RO_PROG/ingress/live_bad
EOF
assert_fail "INGRESS_LIVE_DIR 落在程序目录内必须拒绝" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-99 check

cat > "$STATE_DIR/envs/prod-apisix-99.local.env" <<'EOF'
APISIX_NODE_NAME=apisix_rel_live
INGRESS_LIVE_DIR=./relative_live
EOF
assert_fail "prod-apisix 相对路径 INGRESS_LIVE_DIR 必须拒绝" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-99 check

# 1d. 纯进程环境变量运行（无 *.local.env，模拟运维发布平台注入）
PURE_ENV_STATE="$TMP_ROOT/pure_env_state"
mkdir -p "$PURE_ENV_STATE"
APISIX_NODE_NAME=apisix_env \
INGRESS_LIVE_DIR="$TMP_ROOT/ingress-live" \
    sh "$RO_PROG/run.sh" --project-dir "$PURE_ENV_STATE" prod-apisix-1 check >/dev/null
GRAFANA_ADMIN_PASSWORD=ops-strong-pw \
ALERTMANAGER_CONFIG_FILE="$STATE_DIR/prod-alertmanager.yml" \
    sh "$RO_PROG/run.sh" --project-dir "$PURE_ENV_STATE" prod-monitor-center check >/dev/null
MONGO_PASSWORD=ops-mongo-pw \
REDIS_PASSWORD=ops-redis-pw \
    sh "$RO_PROG/run.sh" --project-dir "$PURE_ENV_STATE" data check >/dev/null
assert_fail "纯环境变量 data 缺 MONGO_PASSWORD 必须拒绝" \
    env REDIS_PASSWORD=ops-redis-pw sh "$RO_PROG/run.sh" --project-dir "$PURE_ENV_STATE" data check
assert_fail "纯环境变量 data 传空白 MONGO_PASSWORD 必须拒绝" \
    env MONGO_PASSWORD="   " REDIS_PASSWORD=ops-redis-pw sh "$RO_PROG/run.sh" --project-dir "$PURE_ENV_STATE" data check

# 2. 两份生产监控清单强制项验证
cat > "$STATE_DIR/envs/prod-monitor-agent.local.env" <<'EOF'
LOKI_PUSH_URL=http://10.0.0.10:3100/loki/api/v1/push
ALLOY_HOST_INSTANCE=prod-host-1
EOF
assert_fail "prod-monitor-agent 缺少 PROMETHEUS_REMOTE_WRITE_URL 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-agent check

cat > "$STATE_DIR/envs/prod-monitor-agent.local.env" <<'EOF'
PROMETHEUS_REMOTE_WRITE_URL=http://10.0.0.10:9090/api/v1/write
ALLOY_HOST_INSTANCE=prod-host-1
EOF
assert_fail "prod-monitor-agent 缺少 LOKI_PUSH_URL 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-agent check

cat > "$STATE_DIR/envs/prod-monitor-agent.local.env" <<'EOF'
PROMETHEUS_REMOTE_WRITE_URL=http://10.0.0.10:9090/api/v1/write
LOKI_PUSH_URL=http://10.0.0.10:3100/loki/api/v1/push
EOF
assert_fail "prod-monitor-agent 缺少 ALLOY_HOST_INSTANCE 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-agent check

cat > "$STATE_DIR/envs/prod-monitor-agent.local.env" <<'EOF'
PROMETHEUS_REMOTE_WRITE_URL=http://10.0.0.10:9090/api/v1/write
LOKI_PUSH_URL=http://10.0.0.10:3100/loki/api/v1/push
ALLOY_HOST_INSTANCE=prod-host-1
EOF
sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-agent check >/dev/null
agent_rendered=$(sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-agent config)
printf '%s\n' "$agent_rendered" | grep -q '^name: skynet-infra-monitor-agent$'
printf '%s\n' "$agent_rendered" | grep -Fq "source: $RO_PROG/monitoring/alloy/config.alloy"

cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<'EOF'
GRAFANA_ADMIN_PASSWORD=strong-pw
EOF
assert_fail "prod-monitor-center 缺少 ALERTMANAGER_CONFIG_FILE 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check

cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<EOF
GRAFANA_ADMIN_PASSWORD=strong-pw
ALERTMANAGER_CONFIG_FILE=$STATE_DIR/missing-alertmanager.yml
EOF
assert_fail "prod-monitor-center 指向不存在的 ALERTMANAGER_CONFIG_FILE 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check

cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<EOF
GRAFANA_ADMIN_PASSWORD=strong-pw
ALERTMANAGER_CONFIG_FILE=$RO_PROG/monitoring/alertmanager/alertmanager.yml
EOF
assert_fail "prod-monitor-center 指向仓内默认 alertmanager.yml 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check

cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<EOF
GRAFANA_ADMIN_PASSWORD=strong-pw
ALERTMANAGER_CONFIG_FILE=$STATE_DIR/prod-alertmanager.yml
EOF
sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check >/dev/null
center_rendered=$(sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center config)
printf '%s\n' "$center_rendered" | grep -q '^name: skynet-infra-monitor-center$'
printf '%s\n' "$center_rendered" | grep -Fq "source: $RO_PROG/monitoring/prometheus/rules"
printf '%s\n' "$center_rendered" | grep -Fq "source: $RO_PROG/monitoring/grafana/dashboards"
printf '%s\n' "$center_rendered" | grep -Fq "source: $STATE_DIR/prod-alertmanager.yml"

# 3. 合法 prod-apisix 默认 0.0.0.0:9080 与只读程序目录渲染验证
cat > "$STATE_DIR/envs/prod-apisix-1.local.env" <<EOF
APISIX_NODE_NAME=apisix_1
INGRESS_LIVE_DIR=$TMP_ROOT/ingress-live
EOF
sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 check >/dev/null
apisix_rendered=$(sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 config)
printf '%s\n' "$apisix_rendered" | grep -q '^name: skynet-infra-ingress-apisix_1$'
printf '%s\n' "$apisix_rendered" | grep -q 'skynet\.metrics\.port: "9092"'
printf '%s\n' "$apisix_rendered" | grep -q 'target: 9080'
printf '%s\n' "$apisix_rendered" | grep -Fq "source: $RO_PROG/ingress/config.yaml"
printf '%s\n' "$apisix_rendered" | grep -Fq "source: $RO_PROG/ingress/entrypoint.sh"
printf '%s\n' "$apisix_rendered" | grep -Fq "source: $TMP_ROOT/ingress-live"

# 4. Compose 全局参数注入拦截
assert_fail "前导 -p 必须被拒" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 -p evil config
assert_fail "后置 --project-name 必须被拒" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 config --project-name evil
assert_fail "后置 --profile 必须被拒" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 config --profile evil

# 5. dev 模式预检、组选择、stop 守卫与默认 127.0.0.1
DEV_STATE="$TMP_ROOT/dev_state"
mkdir -p "$DEV_STATE/envs"

assert_fail "缺少 dev.local.env 必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check
printf 'INFRA_GROUPS=\n' > "$DEV_STATE/dev.local.env"
assert_fail "空 INFRA_GROUPS 必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check
printf 'INFRA_GROUPS=data,unknown\n' > "$DEV_STATE/dev.local.env"
assert_fail "未知组名必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check
printf 'INFRA_GROUPS=data,data\n' > "$DEV_STATE/dev.local.env"
assert_fail "重复组名必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check

printf 'INFRA_GROUPS=data\n' > "$DEV_STATE/dev.local.env"
assert_fail "缺少 data.local.env 必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check
cat > "$DEV_STATE/envs/data.local.env" <<'EOF'
DATA_BIND_HOST=127.0.0.1
MONGO_PUBLISH_PORT=27017
REDIS_PUBLISH_PORT=6379
MONGO_PASSWORD=infra-mongo-pw
REDIS_PASSWORD=infra-redis-pw
EOF
sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check >/dev/null
sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data config | grep -q '^name: skynet-infra-dev-data$'
assert_fail "stop 缺少组名必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev stop
assert_fail "stop 未在 INFRA_GROUPS 中的组必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev stop monitor

INFRA_ING_HOME="$TMP_ROOT/infra_ing_not_created"
printf 'INFRA_GROUPS=data,ingress,monitor\n' > "$DEV_STATE/dev.local.env"
cat > "$DEV_STATE/envs/monitor.local.env" <<'EOF'
GRAFANA_ADMIN_PASSWORD=infra-check-pw
ALLOY_HOST_INSTANCE=infra-guard-host
EOF
cat > "$DEV_STATE/envs/ingress.local.env" <<EOF
APISIX_NODE_NAME=apisix-guard
APISIX_PROXY_BIND_HOST=127.0.0.1
INGRESS_HOME=$INFRA_ING_HOME
EOF
sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check >/dev/null
[ ! -e "$INFRA_ING_HOME" ]
sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" ingress config | grep -q '^name: skynet-infra-dev-ingress$'
mon_dev_rendered=$(sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" monitor config)
printf '%s\n' "$mon_dev_rendered" | grep -q '^name: skynet-infra-dev-monitor$'
printf '%s\n' "$mon_dev_rendered" | grep -Fq "source: $RO_PROG/monitoring/alertmanager/alertmanager.yml"

# 6. dev init fail-closed 状态机验收（单文件 data.local.env 0600，零 secrets/ 目录）
INIT_MOCK_BIN="$TMP_ROOT/init_mock_bin"
mkdir -p "$INIT_MOCK_BIN"
cat > "$INIT_MOCK_BIN/docker" <<'EOF'
#!/bin/sh
if [ "${MOCK_DOCKER_FAIL:-0}" = "1" ]; then
    echo "Cannot connect to the Docker daemon" >&2
    exit 1
fi
case "${1:-}" in
    ps)
        [ -z "${MOCK_HIST_CONTAINER:-}" ] || printf '%s\n' "$MOCK_HIST_CONTAINER"
        exit 0
        ;;
    volume)
        [ -z "${MOCK_HIST_VOLUME:-}" ] || printf '%s\n' "$MOCK_HIST_VOLUME"
        exit 0
        ;;
esac
exec "$REAL_DOCKER" "$@"
EOF
chmod +x "$INIT_MOCK_BIN/docker"

printf 'INFRA_GROUPS=monitor\n' > "$RW_PROG/dev.local.env"
printf 'DATA_BIND_HOST=192.168.99.99\nMONGO_PASSWORD=leaked\nREDIS_PASSWORD=leaked\n' > "$RW_PROG/envs/data.local.env"

EXT_NEW="$TMP_ROOT/ext_init_new"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev init >/dev/null
[ ! -e "$EXT_NEW/project.env" ]
[ ! -e "$EXT_NEW/envs/data.env" ]
[ ! -e "$EXT_NEW/secrets" ]
grep -qx 'INFRA_GROUPS=data' "$EXT_NEW/dev.local.env"
! grep -q '192.168.99.99' "$EXT_NEW/envs/data.local.env"
python3 - "$EXT_NEW/envs/data.local.env" <<'PY'
import os, re, stat, sys
p = sys.argv[1]
assert stat.S_IMODE(os.stat(p).st_mode) == 0o600
kv = {}
for line in open(p, "r", encoding="utf-8"):
    line = line.strip()
    if line and not line.startswith("#") and "=" in line:
        k, v = line.split("=", 1)
        kv[k] = v
for k in ("MONGO_PASSWORD", "REDIS_PASSWORD"):
    assert re.fullmatch(r"[0-9a-f]{64}", kv.get(k, "")), f"{k} 应为 64 位 hex"
PY

# 重复 dev init 幂等（不改动内容与 mtime）
META_1=$(python3 - "$EXT_NEW/envs/data.local.env" <<'PY'
import hashlib, os, stat, sys
p = sys.argv[1]
st = os.stat(p)
print(f"{st.st_mtime_ns}|{stat.S_IMODE(st.st_mode)}|{hashlib.sha256(open(p, 'rb').read()).hexdigest()}")
PY
)
sleep 1
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev init >/dev/null
META_2=$(python3 - "$EXT_NEW/envs/data.local.env" <<'PY'
import hashlib, os, stat, sys
p = sys.argv[1]
st = os.stat(p)
print(f"{st.st_mtime_ns}|{stat.S_IMODE(st.st_mode)}|{hashlib.sha256(open(p, 'rb').read()).hexdigest()}")
PY
)
[ "$META_1" = "$META_2" ]

# fail-closed: Docker 不可用 / 存在历史容器 / 存在历史卷 / 空密码行
EXT_FAIL_DOCKER="$TMP_ROOT/ext_fail_docker"
assert_fail "Docker 不可用时 dev init 拒绝生成" \
    env PATH="$INIT_MOCK_BIN:$PATH" MOCK_DOCKER_FAIL=1 sh "$RW_PROG/run.sh" --project-dir "$EXT_FAIL_DOCKER" dev init
[ ! -e "$EXT_FAIL_DOCKER/envs/data.local.env" ]

EXT_FAIL_CONT="$TMP_ROOT/ext_fail_cont"
assert_fail "存在历史容器时 dev init 拒绝生成" \
    env PATH="$INIT_MOCK_BIN:$PATH" MOCK_HIST_CONTAINER="abc123 skynet-infra-dev-data-mongo-1" \
    sh "$RW_PROG/run.sh" --project-dir "$EXT_FAIL_CONT" dev init
[ ! -e "$EXT_FAIL_CONT/envs/data.local.env" ]

EXT_FAIL_VOL="$TMP_ROOT/ext_fail_vol"
assert_fail "存在历史卷时 dev init 拒绝生成" \
    env PATH="$INIT_MOCK_BIN:$PATH" MOCK_HIST_VOLUME="skynet-infra-dev-data_mongo_data" \
    sh "$RW_PROG/run.sh" --project-dir "$EXT_FAIL_VOL" dev init
[ ! -e "$EXT_FAIL_VOL/envs/data.local.env" ]

# 部分初始化补齐（保留已有 MONGO_PASSWORD 并补齐 REDIS_PASSWORD），遇显式空值报错
EXT_PARTIAL="$TMP_ROOT/ext_partial"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_PARTIAL" dev init >/dev/null
MONGO_BEFORE=$(sed -n 's/^MONGO_PASSWORD=//p' "$EXT_PARTIAL/envs/data.local.env")
grep -v '^REDIS_PASSWORD=' "$EXT_PARTIAL/envs/data.local.env" > "$EXT_PARTIAL/envs/data.local.env.tmp"
mv "$EXT_PARTIAL/envs/data.local.env.tmp" "$EXT_PARTIAL/envs/data.local.env"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_PARTIAL" dev init >/dev/null
MONGO_AFTER=$(sed -n 's/^MONGO_PASSWORD=//p' "$EXT_PARTIAL/envs/data.local.env")
REDIS_AFTER=$(sed -n 's/^REDIS_PASSWORD=//p' "$EXT_PARTIAL/envs/data.local.env")
[ "$MONGO_BEFORE" = "$MONGO_AFTER" ]
[ "${#REDIS_AFTER}" -eq 64 ]

sed 's/^REDIS_PASSWORD=.*/REDIS_PASSWORD=/' "$EXT_PARTIAL/envs/data.local.env" > "$EXT_PARTIAL/envs/data.local.env.tmp"
mv "$EXT_PARTIAL/envs/data.local.env.tmp" "$EXT_PARTIAL/envs/data.local.env"
assert_fail "存在空 REDIS_PASSWORD= 时 dev init 必须报错" \
    env PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_PARTIAL" dev init

# 未选 data 不生成 data.local.env；外部 --project-dir 下 ingress 自动填入仓外 INGRESS_HOME 并可直接通过 dev check
EXT_NO_DATA="$TMP_ROOT/ext_no_data"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NO_DATA" dev init --groups ingress >/dev/null
[ ! -e "$EXT_NO_DATA/envs/data.local.env" ]
[ -f "$EXT_NO_DATA/envs/ingress.local.env" ]
grep -qx "INGRESS_HOME=$EXT_NO_DATA/ingress" "$EXT_NO_DATA/envs/ingress.local.env"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NO_DATA" dev check >/dev/null

# 监控初始密码按环境独立生成，重复 init 不能轮换。
for name in mon1 mon2; do
    PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$TMP_ROOT/$name" dev init --groups monitor >/dev/null
    grep -Eq '^GRAFANA_ADMIN_PASSWORD=[0-9a-f]{64}$' "$TMP_ROOT/$name/envs/monitor.local.env"
done
! cmp -s "$TMP_ROOT/mon1/envs/monitor.local.env" "$TMP_ROOT/mon2/envs/monitor.local.env" || exit 1
cp "$TMP_ROOT/mon1/envs/monitor.local.env" "$TMP_ROOT/original"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$TMP_ROOT/mon1" dev init >/dev/null
cmp "$TMP_ROOT/original" "$TMP_ROOT/mon1/envs/monitor.local.env"

# dev grant / dev ingress 参数守卫
assert_fail "dev grant 必须拒绝未启用 data 组的目录" \
    env PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NO_DATA" dev grant demo_rpg 1
assert_fail "dev grant 必须拒绝保留占位名 skynet_app" \
    env PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev grant skynet_app 1
assert_fail "dev grant 必须拒绝保留占位名 skynet_game" \
    env PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev grant skynet_game 1
assert_fail "dev grant 必须拒绝非法 AREA_ID=0" \
    env PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev grant demo_rpg 0
assert_fail "dev grant 必须拒绝非法 APP_NAME=Bad-Name" \
    env PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev grant Bad-Name 1
assert_fail "dev ingress 在未启用 ingress 组时必须报错" \
    env PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev ingress status

EXT_CONC="$TMP_ROOT/ext_conc"
(PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_CONC" dev init >/dev/null) &
p1=$!
(PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_CONC" dev init >/dev/null) &
p2=$!
wait "$p1"
wait "$p2"
grep -q '^MONGO_PASSWORD=[0-9a-f]\{64\}$' "$EXT_CONC/envs/data.local.env"
grep -q '^REDIS_PASSWORD=[0-9a-f]\{64\}$' "$EXT_CONC/envs/data.local.env"

# 7. 单清单入口归属校验与建容器预检
for sub in check up create run start stop down restart rm kill pause unpause exec; do
    : > "$OWN_TRACE"
    assert_fail "单清单 data $sub 遇其他状态目录归属必须拒绝" \
        env MOCK_OWN_WD="/other/state/dir" \
        sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data "$sub"
    [ ! -s "$OWN_TRACE" ] || { printf '越权场景下 data %s 不应进入 compose: %s\n' "$sub" "$(cat "$OWN_TRACE")" >&2; exit 1; }

    assert_fail "单清单 data $sub 在 Docker 查询失败时必须 fail-closed 拒绝" \
        env MOCK_OWN_DOCKER_FAIL=1 \
        sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data "$sub"
    [ ! -s "$OWN_TRACE" ] || { printf 'Docker 查询失败时 data %s 不应进入 compose: %s\n' "$sub" "$(cat "$OWN_TRACE")" >&2; exit 1; }
done

MOCK_OWN_DOCKER_FAIL=1 \
    sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data config >/dev/null
MOCK_OWN_WD="$DEV_STATE" \
    sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data check >/dev/null

BAD_CREATE_STATE="$TMP_ROOT/bad_create_state"
mkdir -p "$BAD_CREATE_STATE/envs"
cat > "$BAD_CREATE_STATE/envs/data.local.env" <<'EOF'
DATA_BIND_HOST=1.2.3.4
MONGO_PASSWORD=guard-mongo-pw
REDIS_PASSWORD=guard-redis-pw
EOF
for sub in create run; do
    : > "$OWN_TRACE"
    assert_fail "单清单 data $sub 在非法端口绑定下必须被 check_single_env 拦截" \
        env MOCK_OWN_WD="$BAD_CREATE_STATE" \
        sh "$RO_PROG/run.sh" --project-dir "$BAD_CREATE_STATE" data "$sub"
    [ ! -s "$OWN_TRACE" ] || { printf '非法配置下 data %s 不应进入 compose: %s\n' "$sub" "$(cat "$OWN_TRACE")" >&2; exit 1; }
done

# 8. 宿主机环境变量不得覆写 monitoring/images.env 钉死版本
mon_pinned=$(
    PROMETHEUS_IMAGE=evil/prom:bad \
    ALERTMANAGER_IMAGE=evil/am:bad \
    ALLOY_IMAGE=evil/alloy:bad \
    LOKI_IMAGE=evil/loki:bad \
    GRAFANA_IMAGE=evil/graf:bad \
        sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" monitor config
)
! printf '%s\n' "$mon_pinned" | grep -q 'evil/' || { echo "宿主机环境变量覆盖了 monitor 镜像版本" >&2; exit 1; }

# 9. 相对路径 INGRESS_HOME 在 ingress check 与 dev check 均必须被拒
REL_ING_STATE="$TMP_ROOT/rel_ing_state"
mkdir -p "$REL_ING_STATE/envs"
printf 'INFRA_GROUPS=ingress\n' > "$REL_ING_STATE/dev.local.env"
cat > "$REL_ING_STATE/envs/ingress.local.env" <<'EOF'
APISIX_NODE_NAME=apisix-rel
APISIX_PROXY_BIND_HOST=127.0.0.1
INGRESS_HOME=./rel-ingress-home
EOF
assert_fail "单清单 ingress check 必须拒绝相对路径 INGRESS_HOME" \
    sh "$RO_PROG/run.sh" --project-dir "$REL_ING_STATE" ingress check
assert_fail "dev check 必须拒绝相对路径 INGRESS_HOME" \
    sh "$RO_PROG/run.sh" --project-dir "$REL_ING_STATE" dev check

# 10. 离线镜像导出 fail-closed 验收
EXP_MOCK_BIN="$TMP_ROOT/exp_mock_bin"
EXP_OUT_DIR="$TMP_ROOT/exp_out"
mkdir -p "$EXP_MOCK_BIN" "$EXP_OUT_DIR"
cat > "$EXP_MOCK_BIN/docker" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "image" ] && [ "${2:-}" = "inspect" ]; then
    case "$*" in
        *"{{.Os}}/{{.Architecture}}"*) echo "linux/amd64" ;;
        *"{{.Id}}"*)
            if [ "${MOCK_INSPECT_ID_FAIL:-0}" = "1" ]; then
                echo "mock inspect id failure" >&2
                exit 1
            fi
            echo "sha256:abcdef0123456789" ;;
    esac
    exit 0
fi
if [ "${1:-}" = "save" ]; then
    out=""
    if [ "${2:-}" = "-o" ]; then out="$3"; fi
    if [ "${MOCK_SAVE_RC:-0}" != "0" ]; then
        if [ -n "$out" ]; then printf 'partial-corrupt' > "$out"; else printf 'partial-corrupt'; fi
        exit "$MOCK_SAVE_RC"
    fi
    payload="${MOCK_SAVE_PAYLOAD:-valid-fake-tar-payload}"
    if [ -n "$out" ]; then printf '%s' "$payload" > "$out"; else printf '%s' "$payload"; fi
    exit 0
fi
exit 1
EOF
chmod +x "$EXP_MOCK_BIN/docker"

PATH="$EXP_MOCK_BIN:$PATH" OFFLINE=1 \
    make -C "$INFRA_ROOT" export-data DATA_ARCHIVE="$EXP_OUT_DIR/data.tar.gz" >/dev/null
PATH="$EXP_MOCK_BIN:$PATH" OFFLINE=1 \
    make -C "$INFRA_ROOT" export-ingress INGRESS_ARCHIVE="$EXP_OUT_DIR/ingress.tar.gz" >/dev/null
PATH="$EXP_MOCK_BIN:$PATH" OFFLINE=1 ALLOY_IMAGE=evil/alloy:bad \
    make -C "$INFRA_ROOT" export-monitoring MONITORING_ARCHIVE="$EXP_OUT_DIR/mon.tar.gz" >/dev/null
for f in data.tar.gz ingress.tar.gz mon.tar.gz; do
    gzip -t "$EXP_OUT_DIR/$f"
    [ -s "$EXP_OUT_DIR/$f.manifest.txt" ]
done
! grep -q 'evil/alloy' "$EXP_OUT_DIR/mon.tar.gz.manifest.txt"
[ "$(grep -c '^image=' "$EXP_OUT_DIR/mon.tar.gz.manifest.txt")" -eq 5 ]

# 11. 生产角色单清单 init 验收
for dev_grp in data ingress monitor; do
    NO_CREATE_DIR="$TMP_ROOT/no_create_${dev_grp}"
    err_out=$(sh "$RO_PROG/run.sh" --project-dir "$NO_CREATE_DIR" "$dev_grp" init 2>&1 || true)
    assert_fail "$dev_grp init 必须被拒绝" \
        sh "$RO_PROG/run.sh" --project-dir "$NO_CREATE_DIR" "$dev_grp" init
    printf '%s\n' "$err_out" | grep -Fq "dev init --groups $dev_grp"
    [ ! -e "$NO_CREATE_DIR" ]
done

PROD_AGENT_STATE="$TMP_ROOT/prod_agent_init"
sh "$RO_PROG/run.sh" --project-dir "$PROD_AGENT_STATE" prod-monitor-agent init | grep -Fq '[INIT]'
sh "$RO_PROG/run.sh" --project-dir "$PROD_AGENT_STATE" prod-monitor-agent check >/dev/null

PROD_CENTER_STATE="$TMP_ROOT/prod_center_init"
sh "$RO_PROG/run.sh" --project-dir "$PROD_CENTER_STATE" prod-monitor-center init | grep -Fq '[INIT]'
grep -qx "ALERTMANAGER_CONFIG_FILE=$PROD_CENTER_STATE/alertmanager.yml" "$PROD_CENTER_STATE/envs/prod-monitor-center.local.env"
sh "$RO_PROG/run.sh" --project-dir "$PROD_CENTER_STATE" prod-monitor-center check >/dev/null

PROD_APISIX_STATE="$TMP_ROOT/prod_apisix_init"
sh "$RO_PROG/run.sh" --project-dir "$PROD_APISIX_STATE" prod-apisix-1 init | grep -Fq '[INIT]'
sh "$RO_PROG/run.sh" --project-dir "$PROD_APISIX_STATE" prod-apisix-1 check >/dev/null

# 重复 init 幂等
sh "$RO_PROG/run.sh" --project-dir "$PROD_APISIX_STATE" prod-apisix-1 init | grep -Fq '[KEEP]'
sh "$RO_PROG/run.sh" --project-dir "$PROD_CENTER_STATE" prod-monitor-center init | grep -Fq '[KEEP]'

# 12. IMAGE_PREFIX 私仓前缀（全部 8 镜像 + 导出清单）与 DOCKER_DATA_ROOT / DOCKER_SOCK 自定义宿主机路径验收
assert_fail "IMAGE_PREFIX 缺少末尾 / 必须拒绝" \
    env IMAGE_PREFIX="harbor.internal/infra" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data check
assert_fail "export-monitoring 传入缺末尾 / 的 IMAGE_PREFIX 必须拒绝" \
    env PATH="$EXP_MOCK_BIN:$PATH" OFFLINE=1 IMAGE_PREFIX="harbor.internal/infra" \
        make -C "$INFRA_ROOT" export-monitoring MONITORING_ARCHIVE="$EXP_OUT_DIR/bad_mon.tar.gz"
assert_fail "相对路径 DOCKER_DATA_ROOT 必须拒绝" \
    env DOCKER_DATA_ROOT="./docker-data" sh "$RO_PROG/run.sh" --project-dir "$PROD_AGENT_STATE" prod-monitor-agent check
assert_fail "相对路径 DOCKER_SOCK 必须拒绝" \
    env DOCKER_SOCK="docker.sock" sh "$RO_PROG/run.sh" --project-dir "$PROD_AGENT_STATE" prod-monitor-agent check

pref_data=$(IMAGE_PREFIX="harbor.internal/infra/" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data config)
printf '%s\n' "$pref_data" | grep -q 'image: harbor\.internal/infra/mongo:8\.0$'
printf '%s\n' "$pref_data" | grep -q 'image: harbor\.internal/infra/redis:7\.2$'

pref_apisix=$(IMAGE_PREFIX="harbor.internal/infra/" sh "$RO_PROG/run.sh" --project-dir "$PROD_APISIX_STATE" prod-apisix-1 config)
printf '%s\n' "$pref_apisix" | grep -q 'image: harbor\.internal/infra/apache/apisix:3\.21\.0-debian$'

pref_mon=$(
    IMAGE_PREFIX="harbor.internal/infra/" \
    PROMETHEUS_IMAGE="evil/prom:bad" \
    DOCKER_DATA_ROOT="/srv/docker" \
    DOCKER_SOCK="/run/custom-docker.sock" \
        sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" monitor config
)
printf '%s\n' "$pref_mon" | grep -q 'image: harbor\.internal/infra/prom/prometheus:'
printf '%s\n' "$pref_mon" | grep -q 'image: harbor\.internal/infra/grafana/alloy:'
! printf '%s\n' "$pref_mon" | grep -q 'evil/prom'
printf '%s\n' "$pref_mon" | grep -Fq 'source: /srv/docker'
printf '%s\n' "$pref_mon" | grep -Fq 'source: /run/custom-docker.sock'

PATH="$EXP_MOCK_BIN:$PATH" OFFLINE=1 IMAGE_PREFIX="harbor.internal/infra/" \
    make -C "$INFRA_ROOT" export-monitoring MONITORING_ARCHIVE="$EXP_OUT_DIR/pref_mon.tar.gz" >/dev/null
[ "$(grep -c '^image=harbor\.internal/infra/' "$EXP_OUT_DIR/pref_mon.tar.gz.manifest.txt")" -eq 5 ]

# 13. dev grant 监听地址与通告地址（DATA_BIND_HOST / DATA_ADVERTISE_HOST）5 种组合验收
GRANT_MOCK_BIN="$TMP_ROOT/grant_mock_bin"
mkdir -p "$GRANT_MOCK_BIN"
cat > "$GRANT_MOCK_BIN/docker" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "ps" ]; then
    case "$*" in
        *"working_dir"*) exit 0 ;;
        *"service=mongo"*) echo "mock-mongo-1"; exit 0 ;;
        *"service=redis"*) echo "mock-redis-1"; exit 0 ;;
    esac
    exit 0
fi
if [ "${1:-}" = "exec" ]; then
    exit 0
fi
exec "$REAL_DOCKER" "$@"
EOF
cat > "$GRANT_MOCK_BIN/uname" <<'EOF'
#!/bin/sh
printf '%s\n' "${MOCK_UNAME:-Linux}"
EOF
chmod +x "$GRANT_MOCK_BIN/docker" "$GRANT_MOCK_BIN/uname"

make_grant_state() {
    dir=$1
    bind=$2
    adv=$3
    mkdir -p "$dir/envs"
    printf 'INFRA_GROUPS=data\n' > "$dir/dev.local.env"
    {
        printf 'DATA_BIND_HOST=%s\n' "$bind"
        [ -z "$adv" ] || printf 'DATA_ADVERTISE_HOST=%s\n' "$adv"
        printf 'MONGO_PUBLISH_PORT=27017\nREDIS_PUBLISH_PORT=6379\nMONGO_PASSWORD=pw\nREDIS_PASSWORD=pw\n'
    } > "$dir/envs/data.local.env"
    chmod 0600 "$dir/envs/data.local.env"
}

# 13a. Linux 0.0.0.0 + 显式 DATA_ADVERTISE_HOST -> 采用通告地址
GS_ADV="$TMP_ROOT/gs_adv"
make_grant_state "$GS_ADV" "0.0.0.0" "10.0.0.10"
out_adv=$(PATH="$GRANT_MOCK_BIN:$PATH" MOCK_UNAME=Linux sh "$RO_PROG/run.sh" --project-dir "$GS_ADV" dev grant aurora 1)
grep -qx 'MONGO_HOST=10.0.0.10' "$GS_ADV/grants/aurora_1.env"
grep -qx 'REDIS_HOST=10.0.0.10' "$GS_ADV/grants/aurora_1.env"
! printf '%s\n' "$out_adv" | grep -Fq '[WARN]'

# 13b. Linux 绑定具体私网 IP -> 自动采用该 IP
GS_PRIV="$TMP_ROOT/gs_priv"
make_grant_state "$GS_PRIV" "10.0.0.20" ""
PATH="$GRANT_MOCK_BIN:$PATH" MOCK_UNAME=Linux sh "$RO_PROG/run.sh" --project-dir "$GS_PRIV" dev grant aurora 1 >/dev/null
grep -qx 'MONGO_HOST=10.0.0.20' "$GS_PRIV/grants/aurora_1.env"
grep -qx 'REDIS_HOST=10.0.0.20' "$GS_PRIV/grants/aurora_1.env"

# 13c. macOS 回环绑定 -> host.docker.internal
GS_MAC="$TMP_ROOT/gs_mac"
make_grant_state "$GS_MAC" "127.0.0.1" ""
PATH="$GRANT_MOCK_BIN:$PATH" MOCK_UNAME=Darwin sh "$RO_PROG/run.sh" --project-dir "$GS_MAC" dev grant aurora 1 >/dev/null
grep -qx 'MONGO_HOST=host.docker.internal' "$GS_MAC/grants/aurora_1.env"
grep -qx 'REDIS_HOST=host.docker.internal' "$GS_MAC/grants/aurora_1.env"

# 13d. Linux 0.0.0.0 且未配通告地址 -> 允许签发、不写假地址、输出提示
GS_L0="$TMP_ROOT/gs_l0"
make_grant_state "$GS_L0" "0.0.0.0" ""
out_l0=$(PATH="$GRANT_MOCK_BIN:$PATH" MOCK_UNAME=Linux sh "$RO_PROG/run.sh" --project-dir "$GS_L0" dev grant aurora 1)
! grep -q '^MONGO_HOST=' "$GS_L0/grants/aurora_1.env"
! grep -q '^REDIS_HOST=' "$GS_L0/grants/aurora_1.env"
printf '%s\n' "$out_l0" | grep -Fq '[WARN]'
printf '%s\n' "$out_l0" | grep -Fq 'DATA_ADVERTISE_HOST'

# 13e. Linux 127.0.0.1 且未配通告地址 -> 提示容器可达性问题、不写 127.0.0.1
GS_L127="$TMP_ROOT/gs_l127"
make_grant_state "$GS_L127" "127.0.0.1" ""
out_l127=$(PATH="$GRANT_MOCK_BIN:$PATH" MOCK_UNAME=Linux sh "$RO_PROG/run.sh" --project-dir "$GS_L127" dev grant aurora 1)
! grep -q '^MONGO_HOST=' "$GS_L127/grants/aurora_1.env"
printf '%s\n' "$out_l127" | grep -Fq '[WARN]'
printf '%s\n' "$out_l127" | grep -Fq '127.0.0.1'

# 13f. DATA_ADVERTISE_HOST=0.0.0.0 必须拒绝
GS_BAD_ADV="$TMP_ROOT/gs_bad_adv"
make_grant_state "$GS_BAD_ADV" "0.0.0.0" "0.0.0.0"
assert_fail "DATA_ADVERTISE_HOST=0.0.0.0 必须拒绝" \
    env PATH="$GRANT_MOCK_BIN:$PATH" MOCK_UNAME=Linux sh "$RO_PROG/run.sh" --project-dir "$GS_BAD_ADV" dev grant aurora 1

printf 'skynet_infra 6 清单命名/端口红线、环境变量密钥、0.0.0.0/100.64 绑定放行、私仓前缀、自定义 Docker 路径、DATA_ADVERTISE_HOST 与 dev/prod init 状态机验收通过\n'
