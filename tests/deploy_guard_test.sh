#!/bin/sh
# skynet_infra 全部 6 份清单命名/端口守卫、生产监控必填项、外部 --project-dir 挂载归属、
# 临时 9080/内部端口片段测试与 dev init fail-closed 状态机验收。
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

assert_no_containers() {
    proj=$1
    found=$(docker ps -a --filter "label=com.docker.compose.project=$proj" --format '{{.ID}}')
    if [ -n "$found" ]; then
        printf '断言失败：拦截失败场景下不应创建任何容器 project=%s ids=%s\n' "$proj" "$found" >&2
        exit 1
    fi
}

# 复制一份只读版本目录 + 一份可写测试程序目录，绝不污染真实工作区
RO_PROG="$TMP_ROOT/skynet_infra-v0.1.0"
RW_PROG="$TMP_ROOT/rw_infra_prog"
STATE_DIR="$TMP_ROOT/state_dir"
mkdir -p "$RO_PROG" "$RW_PROG" "$STATE_DIR/envs" "$STATE_DIR/secrets/dev" "$TMP_ROOT/ingress-live"
for item in run.sh dev.local.env.example envs stacks ingress monitoring; do
    cp -R "$INFRA_ROOT/$item" "$RO_PROG/"
    cp -R "$INFRA_ROOT/$item" "$RW_PROG/"
done
chmod -R a-w "$RO_PROG"

printf 'guard-mongo-pw\n' > "$STATE_DIR/secrets/dev/mongo.password"
printf 'guard-redis-pw\n' > "$STATE_DIR/secrets/dev/redis.password"
cp "$INFRA_ROOT/monitoring/alertmanager/alertmanager.yml" "$STATE_DIR/prod-alertmanager.yml"

# 1. 端口红线：apisix 9443 与 data/monitor-center 映射地址必须为私网/回环 IPv4；正式服严禁映射 9080；全环境严禁映射 9090/9091/9092/9180
for bad_ip in "0.0.0.0" "1.2.3.4" "010.0.0.4" "::"; do
    cat > "$STATE_DIR/envs/prod-apisix-99.local.env" <<EOF
APISIX_NODE_NAME=apisix_guard_99
APISIX_PROXY_BIND_HOST=$bad_ip
INGRESS_LIVE_DIR=$TMP_ROOT/ingress-live
EOF
    assert_fail "prod-apisix 应拒绝对外绑定 $bad_ip" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-99 check
    assert_fail "prod-apisix up 应拒绝对外绑定 $bad_ip" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-99 up --pull never
    assert_no_containers "skynet-infra-ingress-apisix_guard_99"

    cat > "$STATE_DIR/envs/data.local.env" <<EOF
DATA_BIND_HOST=$bad_ip
SECRETS_DIR=./secrets/dev
EOF
    assert_fail "data 应拒绝对外绑定 $bad_ip" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" data check

    cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<EOF
CENTER_BIND_HOST=$bad_ip
GRAFANA_ADMIN_PASSWORD=check-pw
ALERTMANAGER_CONFIG_FILE=$STATE_DIR/prod-alertmanager.yml
EOF
    assert_fail "prod-monitor-center 应拒绝对外绑定 $bad_ip" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check
done

# 1b. 临时生成 9080 片段与 9090/9091/9092/9180 内部端口片段测试红线拦截（仓库自身不保留 apisix-http-port.yaml）
[ ! -e "$INFRA_ROOT/stacks/apisix-http-port.yaml" ] || { echo "不应保留 stacks/apisix-http-port.yaml" >&2; exit 1; }
cat > "$RW_PROG/stacks/tmp-apisix-9080.yaml" <<'EOF'
services:
  apisix:
    ports:
      - "127.0.0.1:9080:9080"
EOF
cat > "$RW_PROG/envs/prod-apisix-bad9080.env" <<EOF
COMPOSE_FILE=stacks/apisix.yaml:stacks/tmp-apisix-9080.yaml
STACK_ID=bad9080
APISIX_NODE_NAME=bad9080
APISIX_PROXY_BIND_HOST=10.0.0.4
INGRESS_LIVE_DIR=$TMP_ROOT/ingress-live
EOF
assert_fail "正式服 prod-apisix 严禁映射明文 9080" \
    sh "$RW_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-bad9080 check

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
APISIX_PROXY_BIND_HOST=10.0.0.4
INGRESS_LIVE_DIR=$RO_PROG/ingress/live_bad
EOF
assert_fail "INGRESS_LIVE_DIR 落在程序目录内必须拒绝" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-99 check

cat > "$STATE_DIR/envs/prod-apisix-99.local.env" <<'EOF'
APISIX_NODE_NAME=apisix_rel_live
APISIX_PROXY_BIND_HOST=10.0.0.4
INGRESS_LIVE_DIR=./relative_live
EOF
assert_fail "prod-apisix 相对路径 INGRESS_LIVE_DIR 必须拒绝" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-99 check

# 2. 两份生产监控清单强制项验证（绝不静默推本机或使用仓内默认 null alertmanager.yml）
# 2a. prod-monitor-agent 缺任一必填项（PROMETHEUS_REMOTE_WRITE_URL / LOKI_PUSH_URL / ALLOY_HOST_INSTANCE）必败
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

# 2b. prod-monitor-center 缺 CENTER_BIND_HOST / GRAFANA_ADMIN_PASSWORD / ALERTMANAGER_CONFIG_FILE，或指向不存在文件/仓内默认文件必败
cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<'EOF'
CENTER_BIND_HOST=10.0.0.10
GRAFANA_ADMIN_PASSWORD=strong-pw
EOF
assert_fail "prod-monitor-center 缺少 ALERTMANAGER_CONFIG_FILE 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check

cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<EOF
CENTER_BIND_HOST=10.0.0.10
GRAFANA_ADMIN_PASSWORD=strong-pw
ALERTMANAGER_CONFIG_FILE=$STATE_DIR/missing-alertmanager.yml
EOF
assert_fail "prod-monitor-center 指向不存在的 ALERTMANAGER_CONFIG_FILE 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check

cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<EOF
CENTER_BIND_HOST=10.0.0.10
GRAFANA_ADMIN_PASSWORD=strong-pw
ALERTMANAGER_CONFIG_FILE=$RO_PROG/monitoring/alertmanager/alertmanager.yml
EOF
assert_fail "prod-monitor-center 指向仓内默认 alertmanager.yml 必须失败" \
    sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check

cat > "$STATE_DIR/envs/prod-monitor-center.local.env" <<EOF
CENTER_BIND_HOST=10.0.0.10
GRAFANA_ADMIN_PASSWORD=strong-pw
ALERTMANAGER_CONFIG_FILE=$STATE_DIR/prod-alertmanager.yml
EOF
sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center check >/dev/null
center_rendered=$(sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center config)
printf '%s\n' "$center_rendered" | grep -q '^name: skynet-infra-monitor-center$'
printf '%s\n' "$center_rendered" | grep -Fq "source: $RO_PROG/monitoring/prometheus/rules"
printf '%s\n' "$center_rendered" | grep -Fq "source: $RO_PROG/monitoring/grafana/dashboards"
printf '%s\n' "$center_rendered" | grep -Fq "source: $STATE_DIR/prod-alertmanager.yml"

# 3. 合法 prod-apisix 与外部 --project-dir 只读程序目录渲染验证（含升级新版本目录无缝指向新 INFRA_ROOT）
cat > "$STATE_DIR/envs/prod-apisix-1.local.env" <<EOF
APISIX_NODE_NAME=apisix_1
APISIX_PROXY_BIND_HOST=10.0.0.11
INGRESS_LIVE_DIR=$TMP_ROOT/ingress-live
EOF
sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 check >/dev/null
apisix_rendered=$(sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 config)
printf '%s\n' "$apisix_rendered" | grep -q '^name: skynet-infra-ingress-apisix_1$'
printf '%s\n' "$apisix_rendered" | grep -Fq "source: $RO_PROG/ingress/config.yaml"
printf '%s\n' "$apisix_rendered" | grep -Fq "source: $RO_PROG/ingress/entrypoint.sh"
printf '%s\n' "$apisix_rendered" | grep -Fq "source: $TMP_ROOT/ingress-live"

# 4. Compose 全局参数注入拦截
assert_fail "前导 -p 必须被拒" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 -p evil config
assert_fail "后置 --project-name 必须被拒" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 config --project-name evil
assert_fail "后置 --profile 必须被拒" sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-apisix-1 config --profile evil

# 5. dev 模式预检、组选择、非 root 权限拦截、stop 守卫与默认 127.0.0.1 monitor.env
DEV_STATE="$TMP_ROOT/dev_state"
mkdir -p "$DEV_STATE/envs" "$DEV_STATE/secrets/dev"
printf 'infra-mongo-pw\n' > "$DEV_STATE/secrets/dev/mongo.password"
printf 'infra-redis-pw\n' > "$DEV_STATE/secrets/dev/redis.password"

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
SECRETS_DIR=./secrets/dev
EOF
sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check >/dev/null
sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data config | grep -q '^name: skynet-infra-dev-data$'
assert_fail "stop 缺少组名必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev stop
assert_fail "stop 未在 INFRA_GROUPS 中的组必须失败" sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev stop monitor

INFRA_ING_HOME="$TMP_ROOT/infra_ing_not_created"
printf 'INFRA_GROUPS=data,ingress,monitor\n' > "$DEV_STATE/dev.local.env"
# 开发 monitor.local.env 省略 CENTER_BIND_HOST 与 ALERTMANAGER_CONFIG_FILE 时允许回退默认 127.0.0.1 与仓内 alertmanager.yml
cat > "$DEV_STATE/envs/monitor.local.env" <<'EOF'
GRAFANA_ADMIN_PASSWORD=infra-check-pw
ALLOY_HOST_INSTANCE=infra-guard-host
EOF
if [ "$(id -u)" -ne 0 ]; then
    cat > "$DEV_STATE/envs/ingress.local.env" <<EOF
APISIX_NODE_NAME=apisix-guard
APISIX_PROXY_BIND_HOST=127.0.0.1
INGRESS_HOME=$INFRA_ING_HOME
INGRESS_FILE_OWNER=636:636
APISIX_GROUP_ADD=636
EOF
    assert_fail "非 root 用户配置 INGRESS_FILE_OWNER=636:636 必须在 check 阶段即报错" \
        sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check
    [ ! -e "$INFRA_ING_HOME" ]
fi

if [ "$(uname -s)" = "Linux" ] && [ "$(id -u)" -ne 0 ]; then
    cat > "$DEV_STATE/envs/ingress.local.env" <<EOF
APISIX_NODE_NAME=apisix-guard
APISIX_PROXY_BIND_HOST=127.0.0.1
INGRESS_HOME=$INFRA_ING_HOME
INGRESS_FILE_GROUP=$(id -g)
APISIX_GROUP_ADD=$(id -g)
EOF
elif [ "$(uname -s)" = "Linux" ]; then
    cat > "$DEV_STATE/envs/ingress.local.env" <<EOF
APISIX_NODE_NAME=apisix-guard
APISIX_PROXY_BIND_HOST=127.0.0.1
INGRESS_HOME=$INFRA_ING_HOME
INGRESS_FILE_OWNER=636:636
APISIX_GROUP_ADD=636
EOF
else
    cat > "$DEV_STATE/envs/ingress.local.env" <<EOF
APISIX_NODE_NAME=apisix-guard
APISIX_PROXY_BIND_HOST=127.0.0.1
INGRESS_HOME=$INFRA_ING_HOME
APISIX_GROUP_ADD=636
EOF
fi
sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" dev check >/dev/null
[ ! -e "$INFRA_ING_HOME" ]
sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" ingress config | grep -q '^name: skynet-infra-dev-ingress$'
mon_dev_rendered=$(sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" monitor config)
printf '%s\n' "$mon_dev_rendered" | grep -q '^name: skynet-infra-dev-monitor$'
printf '%s\n' "$mon_dev_rendered" | grep -Fq "source: $RO_PROG/monitoring/alertmanager/alertmanager.yml"

# 6. dev init fail-closed 状态机验收
INIT_MOCK_BIN="$TMP_ROOT/init_mock_bin"
mkdir -p "$INIT_MOCK_BIN"
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER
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
    image)
        if [ "${2:-}" = "inspect" ]; then
            exit 1
        fi
        ;;
esac
exec "$REAL_DOCKER" "$@"
EOF
chmod +x "$INIT_MOCK_BIN/docker"

# 在 RW_PROG 内故意写入 *.local.env，验证外部 --project-dir dev init 绝不泄露源目录配置且不拷贝基础清单
printf 'INFRA_GROUPS=monitor\n' > "$RW_PROG/dev.local.env"
printf 'DATA_BIND_HOST=192.168.99.99\nSECRETS_DIR=./secrets/leaked\n' > "$RW_PROG/envs/data.local.env"

EXT_NEW="$TMP_ROOT/ext_init_new"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev init >/dev/null
[ ! -e "$EXT_NEW/project.env" ]
[ ! -e "$EXT_NEW/envs/data.env" ]
grep -qx 'INFRA_GROUPS=data' "$EXT_NEW/dev.local.env"
! grep -q '192.168.99.99' "$EXT_NEW/envs/data.local.env"
[ -f "$EXT_NEW/secrets/dev/mongo.password" ]
[ -f "$EXT_NEW/secrets/dev/redis.password" ]
[ ! -e "$EXT_NEW/secrets/dev/auth.secret" ]
[ ! -e "$EXT_NEW/secrets/dev/admin.secret" ]
python3 - "$EXT_NEW/secrets/dev" <<'PY'
import os, re, stat, sys
d = sys.argv[1]
assert stat.S_IMODE(os.stat(d).st_mode) == 0o700
for fn in ("mongo.password", "redis.password"):
    raw = open(os.path.join(d, fn), "r", encoding="utf-8").read().strip()
    assert re.fullmatch(r"[0-9a-f]{64}", raw), f"{fn} 应为 64 位 hex"
PY

# 重复 dev init 幂等（不改动内容、mtime 与权限）
META_1=$(python3 - "$EXT_NEW/secrets/dev/mongo.password" "$EXT_NEW/secrets/dev/redis.password" <<'PY'
import hashlib, os, stat, sys
for p in sys.argv[1:]:
    st = os.stat(p)
    print(f"{p}|{st.st_mtime_ns}|{stat.S_IMODE(st.st_mode)}|{hashlib.sha256(open(p, 'rb').read()).hexdigest()}")
PY
)
sleep 1
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NEW" dev init >/dev/null
META_2=$(python3 - "$EXT_NEW/secrets/dev/mongo.password" "$EXT_NEW/secrets/dev/redis.password" <<'PY'
import hashlib, os, stat, sys
for p in sys.argv[1:]:
    st = os.stat(p)
    print(f"{p}|{st.st_mtime_ns}|{stat.S_IMODE(st.st_mode)}|{hashlib.sha256(open(p, 'rb').read()).hexdigest()}")
PY
)
[ "$META_1" = "$META_2" ]

# fail-closed: Docker 不可用 / 存在历史容器 / 存在历史卷 / 存在空凭证文件
EXT_FAIL_DOCKER="$TMP_ROOT/ext_fail_docker"
assert_fail "Docker 不可用时 dev init 拒绝生成" \
    env PATH="$INIT_MOCK_BIN:$PATH" MOCK_DOCKER_FAIL=1 sh "$RW_PROG/run.sh" --project-dir "$EXT_FAIL_DOCKER" dev init
[ ! -e "$EXT_FAIL_DOCKER/secrets/dev/mongo.password" ]

EXT_FAIL_CONT="$TMP_ROOT/ext_fail_cont"
assert_fail "存在历史容器时 dev init 拒绝生成" \
    env PATH="$INIT_MOCK_BIN:$PATH" MOCK_HIST_CONTAINER="abc123 skynet-infra-dev-data-mongo-1" \
    sh "$RW_PROG/run.sh" --project-dir "$EXT_FAIL_CONT" dev init
[ ! -e "$EXT_FAIL_CONT/secrets/dev/mongo.password" ]

EXT_FAIL_VOL="$TMP_ROOT/ext_fail_vol"
assert_fail "存在历史卷时 dev init 拒绝生成" \
    env PATH="$INIT_MOCK_BIN:$PATH" MOCK_HIST_VOLUME="skynet-infra-dev-data_mongo_data" \
    sh "$RW_PROG/run.sh" --project-dir "$EXT_FAIL_VOL" dev init
[ ! -e "$EXT_FAIL_VOL/secrets/dev/mongo.password" ]

# 部分初始化补齐（保留已有 mongo.password 并补齐 redis.password），遇空文件报错
EXT_PARTIAL="$TMP_ROOT/ext_partial"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_PARTIAL" dev init >/dev/null
rm -f "$EXT_PARTIAL/secrets/dev/redis.password"
MONGO_BEFORE=$(python3 -c 'import hashlib, os, sys; p=sys.argv[1]; print(os.stat(p).st_mtime_ns, hashlib.sha256(open(p,"rb").read()).hexdigest())' "$EXT_PARTIAL/secrets/dev/mongo.password")
sleep 1
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_PARTIAL" dev init >/dev/null
MONGO_AFTER=$(python3 -c 'import hashlib, os, sys; p=sys.argv[1]; print(os.stat(p).st_mtime_ns, hashlib.sha256(open(p,"rb").read()).hexdigest())' "$EXT_PARTIAL/secrets/dev/mongo.password")
[ "$MONGO_BEFORE" = "$MONGO_AFTER" ]
[ -s "$EXT_PARTIAL/secrets/dev/redis.password" ]

: > "$EXT_PARTIAL/secrets/dev/redis.password"
assert_fail "存在空凭证文件时 dev init 必须报错" \
    env PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_PARTIAL" dev init

# 未选 data 不生成数据库凭证；并发 dev init 互不覆盖
EXT_NO_DATA="$TMP_ROOT/ext_no_data"
PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_NO_DATA" dev init --groups ingress >/dev/null
[ ! -e "$EXT_NO_DATA/secrets" ]
[ ! -e "$EXT_NO_DATA/envs/data.local.env" ]
[ -f "$EXT_NO_DATA/envs/ingress.local.env" ]

EXT_CONC="$TMP_ROOT/ext_conc"
(PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_CONC" dev init >/dev/null) &
p1=$!
(PATH="$INIT_MOCK_BIN:$PATH" sh "$RW_PROG/run.sh" --project-dir "$EXT_CONC" dev init >/dev/null) &
p2=$!
wait "$p1"
wait "$p2"
[ -s "$EXT_CONC/secrets/dev/mongo.password" ]
[ -s "$EXT_CONC/secrets/dev/redis.password" ]

# 7. 单清单入口归属校验与建容器预检（默认全拦仅豁免 config/version；create/run 强制 check_single_env）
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

for sub in check up create run start stop down restart rm kill pause unpause exec; do
    : > "$OWN_TRACE"
    assert_fail "单清单 data $sub 遇其他状态目录归属必须拒绝" \
        env PATH="$OWN_MOCK_BIN:$PATH" MOCK_OWN_WD="/other/state/dir" \
        sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data "$sub"
    [ ! -s "$OWN_TRACE" ] || { printf '越权场景下 data %s 不应进入 compose: %s\n' "$sub" "$(cat "$OWN_TRACE")" >&2; exit 1; }

    assert_fail "单清单 data $sub 在 Docker 查询失败时必须 fail-closed 拒绝" \
        env PATH="$OWN_MOCK_BIN:$PATH" MOCK_OWN_DOCKER_FAIL=1 \
        sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data "$sub"
    [ ! -s "$OWN_TRACE" ] || { printf 'Docker 查询失败时 data %s 不应进入 compose: %s\n' "$sub" "$(cat "$OWN_TRACE")" >&2; exit 1; }
done

# 纯本地只读 config 保持豁免（离线渲染不依赖 Docker 守护进程）
PATH="$OWN_MOCK_BIN:$PATH" MOCK_OWN_DOCKER_FAIL=1 \
    sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data config >/dev/null

# 同目录归属放行
PATH="$OWN_MOCK_BIN:$PATH" MOCK_OWN_WD="$DEV_STATE" \
    sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" data check >/dev/null

# create / run 必须先执行 check_single_env，禁止借 create + start 绕过端口/配置红线
BAD_CREATE_STATE="$TMP_ROOT/bad_create_state"
mkdir -p "$BAD_CREATE_STATE/envs" "$BAD_CREATE_STATE/secrets/dev"
printf 'guard-mongo-pw\n' > "$BAD_CREATE_STATE/secrets/dev/mongo.password"
printf 'guard-redis-pw\n' > "$BAD_CREATE_STATE/secrets/dev/redis.password"
cat > "$BAD_CREATE_STATE/envs/data.local.env" <<'EOF'
DATA_BIND_HOST=0.0.0.0
SECRETS_DIR=./secrets/dev
EOF
for sub in create run; do
    : > "$OWN_TRACE"
    assert_fail "单清单 data $sub 在非法端口绑定下必须被 check_single_env 拦截" \
        env PATH="$OWN_MOCK_BIN:$PATH" MOCK_OWN_WD="$BAD_CREATE_STATE" \
        sh "$RO_PROG/run.sh" --project-dir "$BAD_CREATE_STATE" data "$sub"
    [ ! -s "$OWN_TRACE" ] || { printf '非法配置下 data %s 不应进入 compose: %s\n' "$sub" "$(cat "$OWN_TRACE")" >&2; exit 1; }
done

# 8. 宿主机环境变量不得覆写 monitoring/images.env 钉死版本（P2-2）
mon_pinned=$(
    PROMETHEUS_IMAGE=evil/prom:bad \
    ALERTMANAGER_IMAGE=evil/am:bad \
    ALLOY_IMAGE=evil/alloy:bad \
    LOKI_IMAGE=evil/loki:bad \
    GRAFANA_IMAGE=evil/graf:bad \
        sh "$RO_PROG/run.sh" --project-dir "$DEV_STATE" monitor config
)
! printf '%s\n' "$mon_pinned" | grep -q 'evil/' || { echo "宿主机环境变量覆盖了 monitor 镜像版本" >&2; exit 1; }
prod_center_pinned=$(
    PROMETHEUS_IMAGE=evil/prom:bad \
    ALERTMANAGER_IMAGE=evil/am:bad \
    LOKI_IMAGE=evil/loki:bad \
    GRAFANA_IMAGE=evil/graf:bad \
        sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-center config
)
! printf '%s\n' "$prod_center_pinned" | grep -q 'evil/' || { echo "宿主机环境变量覆盖了 prod-monitor-center 镜像版本" >&2; exit 1; }
prod_agent_pinned=$(
    ALLOY_IMAGE=evil/alloy:bad \
        sh "$RO_PROG/run.sh" --project-dir "$STATE_DIR" prod-monitor-agent config
)
! printf '%s\n' "$prod_agent_pinned" | grep -q 'evil/' || { echo "宿主机环境变量覆盖了 prod-monitor-agent 镜像版本" >&2; exit 1; }

# 9. 相对路径 INGRESS_HOME 在 ingress check 与 dev check 均必须被拒（P2-3）
REL_ING_STATE="$TMP_ROOT/rel_ing_state"
mkdir -p "$REL_ING_STATE/envs"
printf 'INFRA_GROUPS=ingress\n' > "$REL_ING_STATE/dev.local.env"
cat > "$REL_ING_STATE/envs/ingress.local.env" <<'EOF'
APISIX_NODE_NAME=apisix-rel
APISIX_PROXY_BIND_HOST=127.0.0.1
INGRESS_HOME=./rel-ingress-home
APISIX_GROUP_ADD=636
EOF
assert_fail "单清单 ingress check 必须拒绝相对路径 INGRESS_HOME" \
    sh "$RO_PROG/run.sh" --project-dir "$REL_ING_STATE" ingress check
assert_fail "dev check 必须拒绝相对路径 INGRESS_HOME" \
    sh "$RO_PROG/run.sh" --project-dir "$REL_ING_STATE" dev check

# 10. 离线镜像导出 export-data / export-ingress / export-monitoring 正常导出、docker save 失败与清单阶段 inspect 失败 fail-closed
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

# 10a. 三目标正常导出（export-monitoring 同步验证宿主机 ALLOY_IMAGE 不可劫持）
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

# 10b. docker save 返回 42 时三目标必须非 0 退出且不留归档、临时文件或清单
for pair in "export-data:DATA_ARCHIVE" "export-ingress:INGRESS_ARCHIVE" "export-monitoring:MONITORING_ARCHIVE"; do
    tgt=${pair%%:*}
    var=${pair#*:}
    bad_arc="$EXP_OUT_DIR/fail-${tgt}.tar.gz"
    assert_fail "$tgt 在 docker save 返回 42 时必须失败" \
        env PATH="$EXP_MOCK_BIN:$PATH" OFFLINE=1 MOCK_SAVE_RC=42 \
        make -C "$INFRA_ROOT" "$tgt" "${var}=$bad_arc"
    [ ! -e "$bad_arc" ]
    [ ! -e "${bad_arc}.manifest.txt" ]
    for leftover in "$EXP_OUT_DIR"/fail-"${tgt}".tar.gz*; do
        if [ -e "$leftover" ]; then
            printf '断言失败：%s 失败后残留临时文件 %s\n' "$tgt" "$leftover" >&2
            exit 1
        fi
    done
done

# 10c. 清单阶段 docker image inspect 失败时，三目标须保留原有归档与原有清单且不残留临时文件
for triple in "export-data:DATA_ARCHIVE:data.tar.gz" "export-ingress:INGRESS_ARCHIVE:ingress.tar.gz" "export-monitoring:MONITORING_ARCHIVE:mon.tar.gz"; do
    tgt=${triple%%:*}
    rest=${triple#*:}
    var=${rest%%:*}
    fname=${rest#*:}
    arc="$EXP_OUT_DIR/$fname"
    man="${arc}.manifest.txt"
    before_sig=$(python3 - "$arc" "$man" <<'PY'
import hashlib, sys
for p in sys.argv[1:]:
    print(hashlib.sha256(open(p, "rb").read()).hexdigest())
PY
)
    assert_fail "$tgt 在清单 inspect 失败时必须非 0 退出" \
        env PATH="$EXP_MOCK_BIN:$PATH" OFFLINE=1 MOCK_INSPECT_ID_FAIL=1 MOCK_SAVE_PAYLOAD="new-payload-must-not-replace" \
        make -C "$INFRA_ROOT" "$tgt" "${var}=$arc"
    after_sig=$(python3 - "$arc" "$man" <<'PY'
import hashlib, sys
for p in sys.argv[1:]:
    print(hashlib.sha256(open(p, "rb").read()).hexdigest())
PY
)
    [ "$before_sig" = "$after_sig" ] || { printf '断言失败：%s inspect 失败后破坏了既有归档或清单一致性\n' "$tgt" >&2; exit 1; }
    for leftover in "$arc".*.tmp.*; do
        if [ -e "$leftover" ]; then
            printf '断言失败：%s inspect 失败后残留临时文件 %s\n' "$tgt" "$leftover" >&2
            exit 1
        fi
    done
done

# 11. 生产角色单清单 init 验收（全新创建、重复幂等不覆盖、符号链接/非普通文件拦截、开发组拒绝提示与并发安全）
# 11a. data / ingress / monitor 调用单清单 init 必须报错并引导改用 dev init --groups，且不创建目录
for dev_grp in data ingress monitor; do
    NO_CREATE_DIR="$TMP_ROOT/no_create_${dev_grp}"
    err_out=$(sh "$RO_PROG/run.sh" --project-dir "$NO_CREATE_DIR" "$dev_grp" init 2>&1 || true)
    assert_fail "$dev_grp init 必须被拒绝" \
        sh "$RO_PROG/run.sh" --project-dir "$NO_CREATE_DIR" "$dev_grp" init
    printf '%s\n' "$err_out" | grep -Fq "dev init --groups $dev_grp"
    [ ! -e "$NO_CREATE_DIR" ]
done

# 非法角色名与附加参数拒绝且不创建目录；非 init 命令遇不存在状态目录继续报错
for bad_case in "prod-monitor-agent-2:init" "prod-monitor-center-2:init" "prod-apisix-1-bad:init" "prod-monitor-agent:check"; do
    b_env=${bad_case%%:*}
    b_cmd=${bad_case#*:}
    NO_CREATE_BAD="$TMP_ROOT/no_create_${b_env}_${b_cmd}"
    assert_fail "$b_env $b_cmd 必须拒绝" \
        sh "$RO_PROG/run.sh" --project-dir "$NO_CREATE_BAD" "$b_env" "$b_cmd"
    [ ! -e "$NO_CREATE_BAD" ]
done
assert_fail "prod-monitor-agent init 传多余参数必须拒绝" \
    sh "$RO_PROG/run.sh" --project-dir "$TMP_ROOT/no_create_extra" prod-monitor-agent init --extra
[ ! -e "$TMP_ROOT/no_create_extra" ]

# 11b. 全新创建 3 个生产角色状态目录（从只读程序目录驱动），核对文件集合、提示文案与 check 直接可用
PROD_AGENT_STATE="$TMP_ROOT/prod_agent_init"
agent_init_out=$(sh "$RO_PROG/run.sh" --project-dir "$PROD_AGENT_STATE" prod-monitor-agent init)
printf '%s\n' "$agent_init_out" | grep -Fq '[INIT]'
printf '%s\n' "$agent_init_out" | grep -Fq 'PROMETHEUS_REMOTE_WRITE_URL'
printf '%s\n' "$agent_init_out" | grep -Fq 'LOKI_PUSH_URL'
printf '%s\n' "$agent_init_out" | grep -Fq 'ALLOY_HOST_INSTANCE'
cmp -s "$INFRA_ROOT/envs/prod-monitor-agent.local.env.example" "$PROD_AGENT_STATE/envs/prod-monitor-agent.local.env"
[ ! -e "$PROD_AGENT_STATE/dev.local.env" ]
[ ! -e "$PROD_AGENT_STATE/alertmanager.yml" ]
[ ! -e "$PROD_AGENT_STATE/secrets" ]
sh "$RO_PROG/run.sh" --project-dir "$PROD_AGENT_STATE" prod-monitor-agent check >/dev/null

PROD_CENTER_STATE="$TMP_ROOT/prod_center_init"
center_init_out=$(sh "$RO_PROG/run.sh" --project-dir "$PROD_CENTER_STATE" prod-monitor-center init)
printf '%s\n' "$center_init_out" | grep -Fq '[INIT]'
printf '%s\n' "$center_init_out" | grep -Fq 'CENTER_BIND_HOST'
printf '%s\n' "$center_init_out" | grep -Fq 'GRAFANA_ADMIN_PASSWORD'
printf '%s\n' "$center_init_out" | grep -Fq '"null"'
cmp -s "$INFRA_ROOT/monitoring/alertmanager/alertmanager.yml" "$PROD_CENTER_STATE/alertmanager.yml"
grep -qx "ALERTMANAGER_CONFIG_FILE=$PROD_CENTER_STATE/alertmanager.yml" "$PROD_CENTER_STATE/envs/prod-monitor-center.local.env"
[ ! -e "$PROD_CENTER_STATE/dev.local.env" ]
sh "$RO_PROG/run.sh" --project-dir "$PROD_CENTER_STATE" prod-monitor-center check >/dev/null

PROD_APISIX_STATE="$TMP_ROOT/prod_apisix_init"
apisix_init_out=$(sh "$RO_PROG/run.sh" --project-dir "$PROD_APISIX_STATE" prod-apisix-1 init)
printf '%s\n' "$apisix_init_out" | grep -Fq '[INIT]'
printf '%s\n' "$apisix_init_out" | grep -Fq 'APISIX_NODE_NAME'
printf '%s\n' "$apisix_init_out" | grep -Fq 'APISIX_PROXY_BIND_HOST'
printf '%s\n' "$apisix_init_out" | grep -Fq 'INGRESS_LIVE_DIR'
cmp -s "$INFRA_ROOT/envs/prod-apisix.local.env.example" "$PROD_APISIX_STATE/envs/prod-apisix-1.local.env"
[ ! -e "$PROD_APISIX_STATE/dev.local.env" ]
[ ! -e "$PROD_APISIX_STATE/alertmanager.yml" ]
sh "$RO_PROG/run.sh" --project-dir "$PROD_APISIX_STATE" prod-apisix-1 check >/dev/null

# 11c. 重复执行 init 幂等（[KEEP]，保留用户修改内容与 mtime，绝不覆写）
printf '# custom-agent\n' >> "$PROD_AGENT_STATE/envs/prod-monitor-agent.local.env"
printf '# custom-center\n' >> "$PROD_CENTER_STATE/envs/prod-monitor-center.local.env"
printf '# custom-am\n' >> "$PROD_CENTER_STATE/alertmanager.yml"
printf '# custom-apisix\n' >> "$PROD_APISIX_STATE/envs/prod-apisix-1.local.env"
PROD_META_1=$(python3 - \
    "$PROD_AGENT_STATE/envs/prod-monitor-agent.local.env" \
    "$PROD_CENTER_STATE/envs/prod-monitor-center.local.env" \
    "$PROD_CENTER_STATE/alertmanager.yml" \
    "$PROD_APISIX_STATE/envs/prod-apisix-1.local.env" <<'PY'
import hashlib, os, sys
for p in sys.argv[1:]:
    st = os.stat(p)
    print(f"{p}|{st.st_mtime_ns}|{hashlib.sha256(open(p, 'rb').read()).hexdigest()}")
PY
)
sleep 1
sh "$RO_PROG/run.sh" --project-dir "$PROD_AGENT_STATE" prod-monitor-agent init | grep -Fq '[KEEP]'
sh "$RO_PROG/run.sh" --project-dir "$PROD_CENTER_STATE" prod-monitor-center init | grep -Fq '[KEEP]'
sh "$RO_PROG/run.sh" --project-dir "$PROD_APISIX_STATE" prod-apisix-1 init | grep -Fq '[KEEP]'
PROD_META_2=$(python3 - \
    "$PROD_AGENT_STATE/envs/prod-monitor-agent.local.env" \
    "$PROD_CENTER_STATE/envs/prod-monitor-center.local.env" \
    "$PROD_CENTER_STATE/alertmanager.yml" \
    "$PROD_APISIX_STATE/envs/prod-apisix-1.local.env" <<'PY'
import hashlib, os, sys
for p in sys.argv[1:]:
    st = os.stat(p)
    print(f"{p}|{st.st_mtime_ns}|{hashlib.sha256(open(p, 'rb').read()).hexdigest()}")
PY
)
[ "$PROD_META_1" = "$PROD_META_2" ]

# 11d. 符号链接（含悬空软链）与非普通文件拦截，且 fail-closed 不留半成品
SYM_TARGET="$TMP_ROOT/sym_target.txt"
printf 'real-file\n' > "$SYM_TARGET"

SYM_AGENT="$TMP_ROOT/sym_agent"
mkdir -p "$SYM_AGENT/envs"
ln -s "$SYM_TARGET" "$SYM_AGENT/envs/prod-monitor-agent.local.env"
assert_fail "prod-monitor-agent init 必须拒绝符号链接 local.env" \
    sh "$RO_PROG/run.sh" --project-dir "$SYM_AGENT" prod-monitor-agent init

SYM_APISIX="$TMP_ROOT/sym_apisix"
mkdir -p "$SYM_APISIX/envs"
ln -s "$TMP_ROOT/dangling_target" "$SYM_APISIX/envs/prod-apisix-2.local.env"
assert_fail "prod-apisix-2 init 必须拒绝悬空符号链接 local.env" \
    sh "$RO_PROG/run.sh" --project-dir "$SYM_APISIX" prod-apisix-2 init

SYM_CENTER="$TMP_ROOT/sym_center"
mkdir -p "$SYM_CENTER"
ln -s "$SYM_TARGET" "$SYM_CENTER/alertmanager.yml"
assert_fail "prod-monitor-center init 遇符号链接 alertmanager.yml 必须失败且不生成 local.env" \
    sh "$RO_PROG/run.sh" --project-dir "$SYM_CENTER" prod-monitor-center init
[ ! -e "$SYM_CENTER/envs/prod-monitor-center.local.env" ]

SYM_ENVS_DIR="$TMP_ROOT/sym_envs_dir"
mkdir -p "$SYM_ENVS_DIR" "$TMP_ROOT/real_envs_dir"
ln -s "$TMP_ROOT/real_envs_dir" "$SYM_ENVS_DIR/envs"
assert_fail "envs 目录为符号链接时 prod-monitor-agent init 必须拒绝" \
    sh "$RO_PROG/run.sh" --project-dir "$SYM_ENVS_DIR" prod-monitor-agent init

DIR_COLLIDE="$TMP_ROOT/dir_collide"
mkdir -p "$DIR_COLLIDE/alertmanager.yml"
assert_fail "alertmanager.yml 为目录时 prod-monitor-center init 必须拒绝" \
    sh "$RO_PROG/run.sh" --project-dir "$DIR_COLLIDE" prod-monitor-center init
[ ! -e "$DIR_COLLIDE/envs/prod-monitor-center.local.env" ]

# 并发 prod-monitor-center init 互不冲突
PROD_CONC="$TMP_ROOT/prod_conc"
(sh "$RO_PROG/run.sh" --project-dir "$PROD_CONC" prod-monitor-center init >/dev/null) &
cp1=$!
(sh "$RO_PROG/run.sh" --project-dir "$PROD_CONC" prod-monitor-center init >/dev/null) &
cp2=$!
wait "$cp1"
wait "$cp2"
[ -s "$PROD_CONC/alertmanager.yml" ]
[ -s "$PROD_CONC/envs/prod-monitor-center.local.env" ]

printf 'skynet_infra 6 清单命名/端口红线、单清单归属保护、生产监控强制项、镜像钉死、绝对路径、离线导出 fail-closed、dev init 与生产角色 init 状态机验收通过\n'
