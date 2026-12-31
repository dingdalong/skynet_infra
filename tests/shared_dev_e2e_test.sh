#!/bin/sh
# 共享开发环境跨仓真实联调端到端验收（make test-shared-dev）：
# 需外部传入 SKYNET_GAME_DIR；遇本机已存在 skynet-infra-dev-* 容器或数据卷会主动拒跑。
# 在隔离状态目录与 umask 077 下部署 data + ingress + monitor，并启动三个游戏工作空间（游戏 A 1/2 区、游戏 B 1 区），
# 验证安全初始化闭环、公共设施零重启复用、配表热载隔离、跨游戏 Admin 互拒、APISIX WSS 路径隔离与监控隔离。
set -eu
umask 077

SCRIPT_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
INFRA_ROOT=$(CDPATH= cd -P "$SCRIPT_DIR/.." && pwd)
INFRA_SH="$INFRA_ROOT/run.sh"
CTL_SH="$INFRA_ROOT/ingress/apisix-ctl.sh"

: "${SKYNET_GAME_DIR:?缺少 SKYNET_GAME_DIR（指向 skynet_game 仓库目录）}"
SKYNET_GAME_DIR=$(CDPATH= cd -P "$SKYNET_GAME_DIR" && pwd)
WS_LIB_DIR="$SKYNET_GAME_DIR/server/tests/lib"
if [ ! -f "$WS_LIB_DIR/ws_client.py" ]; then
    printf '找不到游戏仓共用探针库: %s/ws_client.py\n' "$WS_LIB_DIR" >&2
    exit 1
fi

for grp in data ingress monitor; do
    proj="skynet-infra-dev-$grp"
    if [ -n "$(docker ps -a --filter "label=com.docker.compose.project=$proj" -q)" ]; then
        printf '冲突：检测到已存在的公共设施容器（project=%s），拒绝覆盖运行\n' "$proj" >&2
        exit 1
    fi
    if [ -n "$(docker volume ls --filter "label=com.docker.compose.project=$proj" -q)" ]; then
        printf '冲突：检测到已存在的公共设施卷（project=%s），拒绝覆盖运行\n' "$proj" >&2
        exit 1
    fi
done

HOST_OS=$(uname -s)
HOST_UID=$(id -u)
HOST_GID=$(id -g)

if [ "$HOST_OS" = "Darwin" ]; then
    INFRA_BIND_HOST="${SHARED_E2E_BIND_HOST:-127.0.0.1}"
    GAME_DATA_HOST="${SHARED_E2E_DATA_HOST:-host.docker.internal}"
    INGRESS_FILE_OWNER=""
    INGRESS_FILE_GROUP=""
    APISIX_GROUP_ADD="636"
    EXPECTED_JSON_MODE="600"
else
    BRIDGE_GW=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true)
    [ -n "$BRIDGE_GW" ] || BRIDGE_GW="172.17.0.1"
    INFRA_BIND_HOST="${SHARED_E2E_BIND_HOST:-$BRIDGE_GW}"
    GAME_DATA_HOST="${SHARED_E2E_DATA_HOST:-$INFRA_BIND_HOST}"
    if [ "$HOST_UID" -eq 0 ]; then
        INGRESS_FILE_OWNER="636:636"
        INGRESS_FILE_GROUP=""
        APISIX_GROUP_ADD="636"
        EXPECTED_JSON_MODE="600"
    else
        INGRESS_FILE_OWNER=""
        INGRESS_FILE_GROUP="$HOST_GID"
        APISIX_GROUP_ADD="$HOST_GID"
        EXPECTED_JSON_MODE="640"
    fi
fi

export APISIX_GROUP_ADD
MONGO_PORT="${SHARED_E2E_MONGO_PORT:-37217}"
REDIS_PORT="${SHARED_E2E_REDIS_PORT:-36579}"
APISIX_PORT="${SHARED_E2E_APISIX_PORT:-39543}"
PROM_PORT="${SHARED_E2E_PROM_PORT:-39190}"
AM_PORT="${SHARED_E2E_AM_PORT:-39193}"
LOKI_PORT="${SHARED_E2E_LOKI_PORT:-33200}"
GRAFANA_PORT="${SHARED_E2E_GRAFANA_PORT:-33100}"
ALLOY_PORT="${SHARED_E2E_ALLOY_PORT:-32445}"

python3 - "$INFRA_BIND_HOST" "$MONGO_PORT" "$REDIS_PORT" "$APISIX_PORT" "$PROM_PORT" "$AM_PORT" "$LOKI_PORT" "$GRAFANA_PORT" "$ALLOY_PORT" <<'PY'
import socket, sys
host = sys.argv[1]
for p_str in sys.argv[2:]:
    p = int(p_str)
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(0.3)
    try:
        if s.connect_ex((host, p)) == 0:
            sys.stderr.write(f"冲突：端口 {host}:{p} 已被占用，请释放或通过 SHARED_E2E_*_PORT 覆写\n")
            sys.exit(1)
    finally:
        s.close()
PY

RAND_HEX=$(od -An -N 5 -tx1 /dev/urandom | tr -d ' \n')
APP_A="sh_${RAND_HEX}_a"
APP_A_SLUG=$(printf '%s' "$APP_A" | tr '_' '-')
APP_B="sh_${RAND_HEX}_b"
APP_B_SLUG=$(printf '%s' "$APP_B" | tr '_' '-')
FW_TAG=$(sh "$SKYNET_GAME_DIR/server/tools/fw_image_tag.sh" "$SKYNET_GAME_DIR")

TMP_DIR=$(mktemp -d /tmp/skynet-shared-dev-e2e.XXXXXX)
TMP_INFRA="$TMP_DIR/infra_state"
ING_HOME="$TMP_DIR/ingress_home"
CERT_DIR="$TMP_DIR/certs_work"
WS_A1="$TMP_DIR/ws_a1"
WS_A2="$TMP_DIR/ws_a2"
WS_B1="$TMP_DIR/ws_b1"

GRAFANA_PW="sh-grafana-${RAND_HEX}"
SNI_HOST="shared-e2e.local"
APISIX_C=""

cleanup() {
    rc=$?
    trap - EXIT
    if [ "$rc" -ne 0 ]; then
        for proj in "dev-${APP_A_SLUG}-1" "dev-${APP_A_SLUG}-2" "dev-${APP_B_SLUG}-1"; do
            for cid in $(docker ps -a --filter "label=com.docker.compose.project=$proj" -q 2>/dev/null || true); do
                cname=$(docker inspect -f '{{.Name}}' "$cid" 2>/dev/null | sed 's#^/##' || echo "$cid")
                printf '===== logs %s =====\n' "$cname" >&2
                docker logs --tail 25 "$cid" >&2 || true
            done
        done
    fi
    if [ -n "$APISIX_C" ]; then
        for net in "dev-${APP_A_SLUG}-1_default" "dev-${APP_A_SLUG}-2_default" "dev-${APP_B_SLUG}-1_default"; do
            docker network disconnect -f "$net" "$APISIX_C" >/dev/null 2>&1 || true
        done
    fi
    for ws in "$WS_B1" "$WS_A2" "$WS_A1"; do
        if [ -f "$ws/server/deploy/run.sh" ]; then
            FRAMEWORK_DIR="$SKYNET_GAME_DIR" sh "$ws/server/deploy/run.sh" dev down >/dev/null 2>&1 || true
        fi
    done
    for grp in monitor ingress data; do
        docker compose -p "skynet-infra-dev-$grp" down -v >/dev/null 2>&1 || true
    done
    for net in "dev-${APP_A_SLUG}-1_default" "dev-${APP_A_SLUG}-2_default" "dev-${APP_B_SLUG}-1_default"; do
        docker network rm "$net" >/dev/null 2>&1 || true
    done
    for img in \
        "${APP_A_SLUG}-gate:dev-1" "${APP_A_SLUG}-game:dev-1" "${APP_A_SLUG}-center:dev-1" \
        "${APP_A_SLUG}-gate:dev-2" "${APP_A_SLUG}-game:dev-2" "${APP_A_SLUG}-center:dev-2" \
        "${APP_B_SLUG}-gate:dev-1" "${APP_B_SLUG}-game:dev-1" "${APP_B_SLUG}-center:dev-1"; do
        docker image rm -f "$img" >/dev/null 2>&1 || true
    done
    rm -rf "$TMP_DIR"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

file_mode() {
    python3 -c 'import os, stat, sys; print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode), "o"))' "$1"
}

printf '[Shared-E2E 1/6] 在 umask 077 下通过 skynet_infra/run.sh dev init 初始化并启动隔离公共设施（data + ingress + monitor）...\n'
mkdir -p "$CERT_DIR" "$WS_A1" "$WS_A2" "$WS_B1"

sh "$INFRA_SH" --project-dir "$TMP_INFRA" dev init --groups data,ingress,monitor

cat > "$TMP_INFRA/envs/data.local.env" <<EOF
DATA_BIND_HOST=$INFRA_BIND_HOST
MONGO_PUBLISH_PORT=$MONGO_PORT
REDIS_PUBLISH_PORT=$REDIS_PORT
SECRETS_DIR=./secrets/dev
EOF

cat > "$TMP_INFRA/envs/ingress.local.env" <<EOF
APISIX_NODE_NAME=apisix-shared-e2e
APISIX_PROXY_BIND_HOST=$INFRA_BIND_HOST
APISIX_PROXY_PORT=$APISIX_PORT
INGRESS_HOME=$ING_HOME
INGRESS_FILE_OWNER=$INGRESS_FILE_OWNER
INGRESS_FILE_GROUP=$INGRESS_FILE_GROUP
APISIX_GROUP_ADD=$APISIX_GROUP_ADD
EOF

cat > "$TMP_INFRA/envs/monitor.local.env" <<EOF
CENTER_BIND_HOST=$INFRA_BIND_HOST
PROMETHEUS_PORT=$PROM_PORT
ALERTMANAGER_PORT=$AM_PORT
LOKI_PORT=$LOKI_PORT
GRAFANA_PORT=$GRAFANA_PORT
ALLOY_HTTP_PORT=$ALLOY_PORT
GRAFANA_ADMIN_PASSWORD=$GRAFANA_PW
ALLOY_HOST_INSTANCE=shared-e2e-host
EOF

INFRA_SEC_META_BEFORE=$(python3 - "$TMP_INFRA/secrets/dev/mongo.password" "$TMP_INFRA/secrets/dev/redis.password" "$TMP_INFRA/envs/data.local.env" <<'PY'
import hashlib, os, sys
for p in sys.argv[1:]:
    st = os.stat(p)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    print(f"{p}|{st.st_mtime_ns}|{h}")
PY
)
sleep 1
sh "$INFRA_SH" --project-dir "$TMP_INFRA" dev init
INFRA_SEC_META_AFTER=$(python3 - "$TMP_INFRA/secrets/dev/mongo.password" "$TMP_INFRA/secrets/dev/redis.password" "$TMP_INFRA/envs/data.local.env" <<'PY'
import hashlib, os, sys
for p in sys.argv[1:]:
    st = os.stat(p)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    print(f"{p}|{st.st_mtime_ns}|{h}")
PY
)
[ "$INFRA_SEC_META_BEFORE" = "$INFRA_SEC_META_AFTER" ] || {
    printf '断言失败：重复执行 dev init 修改了已有凭证或配置文件\nBEFORE:\n%s\nAFTER:\n%s\n' \
        "$INFRA_SEC_META_BEFORE" "$INFRA_SEC_META_AFTER" >&2
    exit 1
}

sh "$INFRA_SH" --project-dir "$TMP_INFRA" dev check
if [ "${OFFLINE:-0}" = "1" ] || [ "${OFFLINE:-0}" = "true" ]; then
    sh "$INFRA_SH" --project-dir "$TMP_INFRA" dev up --pull never
else
    sh "$INFRA_SH" --project-dir "$TMP_INFRA" dev up
fi
sh "$INFRA_SH" --project-dir "$TMP_INFRA" dev status

openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$CERT_DIR/shared.key" -out "$CERT_DIR/shared.crt" \
    -days 30 -subj "/CN=$SNI_HOST" \
    -addext "subjectAltName=DNS:$SNI_HOST" >/dev/null 2>&1
INGRESS_HOME="$ING_HOME" INGRESS_FILE_OWNER="$INGRESS_FILE_OWNER" INGRESS_FILE_GROUP="$INGRESS_FILE_GROUP" \
    INGRESS_SSL_CAFILE="$CERT_DIR/shared.crt" \
    sh "$CTL_SH" ssl-set ssl_shared "$CERT_DIR/shared.crt" "$CERT_DIR/shared.key" "$SNI_HOST"
printf 'INGRESS_SSL_CAFILE=%s\n' "$CERT_DIR/shared.crt" >> "$TMP_INFRA/envs/ingress.local.env"

APISIX_C=$(docker ps --filter "label=com.docker.compose.project=skynet-infra-dev-ingress" \
    --filter "label=com.docker.compose.service=apisix" --format '{{.Names}}' | head -n 1)
MONGO_C=$(docker ps --filter "label=com.docker.compose.project=skynet-infra-dev-data" \
    --filter "label=com.docker.compose.service=mongo" --format '{{.Names}}' | head -n 1)

actual_mode=$(file_mode "$ING_HOME/live/apisix.json")
[ "$actual_mode" = "$EXPECTED_JSON_MODE" ] || {
    printf 'APISIX live/apisix.json 权限不符：期望=%s 实际=%s\n' "$EXPECTED_JSON_MODE" "$actual_mode" >&2
    exit 1
}
docker exec "$APISIX_C" test -r /opt/apisix-live/apisix.json

INFRA_SNAPSHOT="$TMP_DIR/infra_snapshot.txt"
capture_infra_state() {
    out_file=$1
    : > "$out_file"
    for grp_svc in \
        "data:mongo" "data:redis" "ingress:apisix" \
        "monitor:prometheus" "monitor:alertmanager" "monitor:loki" "monitor:grafana" "monitor:alloy"; do
        grp=${grp_svc%%:*}
        svc=${grp_svc#*:}
        cid=$(docker ps --filter "label=com.docker.compose.project=skynet-infra-dev-$grp" \
            --filter "label=com.docker.compose.service=$svc" --format '{{.ID}}' | head -n 1)
        started=$(docker inspect -f '{{.State.StartedAt}}' "$cid")
        printf '%s:%s=%s@%s\n' "$grp" "$svc" "$cid" "$started" >> "$out_file"
    done
}
capture_infra_state "$INFRA_SNAPSHOT"

printf '[Shared-E2E 2/6] 准备并独立启动三个游戏工作空间（%s/1, %s/2, %s/1）...\n' "$APP_A" "$APP_A" "$APP_B"

setup_workspace() {
    ws_dir=$1
    app_name=$2
    area_id=$3
    marker=$4
    enable_gm=${5:-0}

    cp -R "$SKYNET_GAME_DIR/server/tests/fixtures/app/." "$ws_dir/"
    printf 'APP_NAME=%s\n' "$app_name" > "$ws_dir/server/deploy/project.env"
    sed "s/Demo Alpha/$marker/" "$ws_dir/data/demo.lua" > "$ws_dir/data/demo.lua.tmp"
    mv "$ws_dir/data/demo.lua.tmp" "$ws_dir/data/demo.lua"

    cat > "$ws_dir/server/deploy/envs/dev.local.env" <<EOF
AREA_ID=$area_id
MONGO_HOST=$GAME_DATA_HOST
MONGO_PORT=$MONGO_PORT
MONGO_USERNAME=root
REDIS_HOST=$GAME_DATA_HOST
REDIS_PORT=$REDIS_PORT
GATE_WS_BIND_HOST=127.0.0.1
SECRETS_DIR=./secrets/local
EOF
    if [ "$enable_gm" -eq 1 ]; then
        printf 'DEV_ENABLE_GM_PORT=1\nGM_BIND_HOST=127.0.0.1\n' >> "$ws_dir/server/deploy/envs/dev.local.env"
    fi

    make -C "$ws_dir/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" dev-init INFRA_SECRETS_DIR="$TMP_INFRA/secrets/dev"
}

setup_workspace "$WS_A1" "$APP_A" 1 "Marker-A1" 1
setup_workspace "$WS_A2" "$APP_A" 2 "Marker-A2" 0
setup_workspace "$WS_B1" "$APP_B" 1 "Marker-B1" 1

python3 - "$TMP_INFRA/secrets/dev" "$WS_A1/server/deploy/secrets/local" "$WS_A2/server/deploy/secrets/local" "$WS_B1/server/deploy/secrets/local" <<'PY'
import os, sys
infra_dir, a1, a2, b1 = sys.argv[1:5]
for fname in ("mongo.password", "redis.password"):
    src_p = os.path.join(infra_dir, fname)
    src_st = os.lstat(src_p)
    src_bytes = open(src_p, "rb").read()
    assert len(src_bytes.strip()) == 64, f"{src_p} 长度异常"
    for ws_dir in (a1, a2, b1):
        dst_p = os.path.join(ws_dir, fname)
        assert not os.path.islink(dst_p), f"{dst_p} 不得是符号链接"
        dst_st = os.lstat(dst_p)
        assert (dst_st.st_dev, dst_st.st_ino) != (src_st.st_dev, src_st.st_ino), f"{dst_p} 不得是硬链接"
        assert open(dst_p, "rb").read() == src_bytes, f"{dst_p} 与公共数据凭证不一致"

admin_a1 = open(os.path.join(a1, "admin.secret"), "rb").read().strip()
admin_a2 = open(os.path.join(a2, "admin.secret"), "rb").read().strip()
admin_b1 = open(os.path.join(b1, "admin.secret"), "rb").read().strip()
assert len(admin_a1) == 64 and len(admin_b1) == 64
assert admin_a1 != admin_b1, "不同游戏的 admin.secret 必须互不相同"
assert admin_a1 != admin_a2, "不同工作空间的 admin.secret 必须互不相同"
print("OK: dev-init 凭证一致性、独立拷贝与跨游戏 admin.secret 隔离验证通过")
PY

WS_A1_META_BEFORE=$(python3 - \
    "$WS_A1/server/deploy/secrets/local/mongo.password" \
    "$WS_A1/server/deploy/secrets/local/redis.password" \
    "$WS_A1/server/deploy/secrets/local/auth.secret" \
    "$WS_A1/server/deploy/secrets/local/admin.secret" \
    "$WS_A1/server/deploy/envs/dev.local.env" <<'PY'
import hashlib, os, sys
for p in sys.argv[1:]:
    st = os.stat(p)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    print(f"{p}|{st.st_mtime_ns}|{h}")
PY
)
sleep 1
make -C "$WS_A1/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" dev-init INFRA_SECRETS_DIR="$TMP_INFRA/secrets/dev"
WS_A1_META_AFTER=$(python3 - \
    "$WS_A1/server/deploy/secrets/local/mongo.password" \
    "$WS_A1/server/deploy/secrets/local/redis.password" \
    "$WS_A1/server/deploy/secrets/local/auth.secret" \
    "$WS_A1/server/deploy/secrets/local/admin.secret" \
    "$WS_A1/server/deploy/envs/dev.local.env" <<'PY'
import hashlib, os, sys
for p in sys.argv[1:]:
    st = os.stat(p)
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    print(f"{p}|{st.st_mtime_ns}|{h}")
PY
)
[ "$WS_A1_META_BEFORE" = "$WS_A1_META_AFTER" ] || {
    printf '断言失败：重复执行 make dev-init 修改了已有凭证或 dev.local.env\nBEFORE:\n%s\nAFTER:\n%s\n' \
        "$WS_A1_META_BEFORE" "$WS_A1_META_AFTER" >&2
    exit 1
}

ADMIN_SECRET_A1=$(tr -d '\r\n' < "$WS_A1/server/deploy/secrets/local/admin.secret")
ADMIN_SECRET_B1=$(tr -d '\r\n' < "$WS_B1/server/deploy/secrets/local/admin.secret")

OFFLINE=1 make -C "$WS_A1/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" FW_IMAGE_TAG="$FW_TAG" framework-base-images >/dev/null
env -u INGRESS_HOME OFFLINE=1 make -C "$WS_A1/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" FW_IMAGE_TAG="$FW_TAG" up
env -u INGRESS_HOME OFFLINE=1 make -C "$WS_A2/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" FW_IMAGE_TAG="$FW_TAG" up
env -u INGRESS_HOME OFFLINE=1 make -C "$WS_B1/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" FW_IMAGE_TAG="$FW_TAG" up

printf '[Shared-E2E 3/6] 公共维护端为三个区各登记一次 Gate，验证真实 WSS 路径、业务与错路隔离...\n'

connect_and_register_gate() {
    app_name=$1
    app_slug=$2
    area_id=$3
    proj="dev-${app_slug}-${area_id}"
    net="${proj}_default"
    gate_c=$(docker ps --filter "label=com.docker.compose.project=$proj" \
        --filter "label=com.docker.compose.service=gate" --format '{{.Names}}' | head -n 1)
    docker network connect "$net" "$APISIX_C"
    gate_ip=$(docker inspect -f "{{with index .NetworkSettings.Networks \"$net\"}}{{.IPAddress}}{{end}}" "$gate_c")
    INGRESS_HOME="$ING_HOME" INGRESS_FILE_OWNER="$INGRESS_FILE_OWNER" INGRESS_FILE_GROUP="$INGRESS_FILE_GROUP" \
        INGRESS_SSL_CAFILE="$CERT_DIR/shared.crt" \
        sh "$CTL_SH" gate-add "$app_name" "$area_id" gate "${gate_ip}:19100" >&2
    printf '%s' "$gate_ip"
}

GATE_A1_IP=$(connect_and_register_gate "$APP_A" "$APP_A_SLUG" 1)
GATE_A2_IP=$(connect_and_register_gate "$APP_A" "$APP_A_SLUG" 2)
GATE_B1_IP=$(connect_and_register_gate "$APP_B" "$APP_B_SLUG" 1)

GATE_A1_PORT=$(FRAMEWORK_DIR="$SKYNET_GAME_DIR" sh "$WS_A1/server/deploy/run.sh" dev port gate 19100 | head -n 1 | awk -F: '{print $NF}')
CENTER_A1_PORT=$(FRAMEWORK_DIR="$SKYNET_GAME_DIR" sh "$WS_A1/server/deploy/run.sh" dev port center 19203 | head -n 1 | awk -F: '{print $NF}')
CENTER_B1_PORT=$(FRAMEWORK_DIR="$SKYNET_GAME_DIR" sh "$WS_B1/server/deploy/run.sh" dev port center 19203 | head -n 1 | awk -F: '{print $NF}')

probe_wss_echo() {
    path=$1
    expected_marker=$2
    account=${3:-shared_hero}
    PYTHONPATH="$WS_LIB_DIR" python3 - "$INFRA_BIND_HOST" "$APISIX_PORT" "$path" "$SNI_HOST" "$CERT_DIR/shared.crt" "$account" "$expected_marker" <<'PY'
import sys, time
import ws_client as p

host, port, path, sni, cafile, account, expected = (
    sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7]
)
last_err = None
for _ in range(15):
    c = p.WssGameClient(host, port, path, sni=sni, cafile=cafile, use_tls=True, timeout=5.0)
    try:
        st = c.connect()
        if st != 101:
            last_err = f"handshake status={st}"
            time.sleep(0.5)
            continue
        lf, _ = c.request("LoginReq", p.encode_login_req(account, "1.0.0"))
        assert lf["code"] == 0, f"LoginReq failed code={lf['code']}"
        rf, _ = c.request("ReadyReq", b"")
        assert rf["code"] == 0, f"ReadyReq failed code={rf['code']}"
        ef, _ = c.request("EchoReq", p.encode_echo_req("hi"))
        assert ef["code"] == 0, f"EchoReq failed code={ef['code']}"
        eres = p.decode_echo_res(ef["payload"])
        assert eres["demo_item_name"] == expected, f"path={path}: expected={expected!r} actual={eres['demo_item_name']!r}"
        c.close()
        sys.exit(0)
    except Exception as exc:
        last_err = repr(exc)
        c.close()
        time.sleep(0.5)
sys.stderr.write(f"WSS 探测失败 path={path}: {last_err}\n")
sys.exit(1)
PY
}

probe_wss_echo "/g/${APP_A}/area_1/ws" "Marker-A1"
probe_wss_echo "/g/${APP_A}/area_2/ws" "Marker-A2"
probe_wss_echo "/g/${APP_B}/area_1/ws" "Marker-B1"

PYTHONPATH="$WS_LIB_DIR" python3 - "$GATE_A1_PORT" "$APP_A" "$APP_B" <<'PY'
import sys
import ws_client as p

port, app_a, app_b = int(sys.argv[1]), sys.argv[2], sys.argv[3]
bad_paths = [f"/g/{app_a}/area_2/ws", f"/g/{app_b}/area_1/ws", "/ws"]
for bad in bad_paths:
    c = p.WssGameClient("127.0.0.1", port, bad, use_tls=False, timeout=3.0)
    try:
        st = c.connect()
        if st != 101:
            continue
        try:
            lf, _ = c.request("LoginReq", p.encode_login_req("wrong_path_user", "1.0.0"), timeout=2.0)
            raise AssertionError(f"错路 {bad} 不应收到登录响应: {lf}")
        except (EOFError, OSError, TimeoutError):
            pass
    finally:
        c.close()
print("OK: 错区/异游戏同区/裸路径全部被拒绝")
PY

docker exec "$MONGO_C" mongosh --quiet --eval "
    const admin = db.getSiblingDB('admin');
    const pw = require('fs').readFileSync('/run/secrets/mongo.password', 'utf8').replace(/[\\r\\n]+\$/, '');
    const auth = admin.auth('root', pw);
    if (!(auth === 1 || auth.ok === 1)) quit(1);
    if (db.getSiblingDB('${APP_A}_1').accounts.countDocuments({ account: 'wrong_path_user' }) !== 0) quit(2);
"

printf '[Shared-E2E 4/6] 验证工作空间配表热载隔离与跨游戏 Admin 签名互拒（仅改 %s/1 并 reload_data，%s/2 不变）...\n' "$APP_A" "$APP_A"
sed 's/Marker-A1/Marker-A1-Hot/' "$WS_A1/data/demo.lua" > "$TMP_DIR/demo_a1_hot.lua"
cat "$TMP_DIR/demo_a1_hot.lua" > "$WS_A1/data/demo.lua"

python3 - "$CENTER_A1_PORT" "$ADMIN_SECRET_A1" "$CENTER_B1_PORT" "$ADMIN_SECRET_B1" <<'PY'
import hashlib, hmac, json, sys, time, urllib.error, urllib.request

port_a, secret_a, port_b, secret_b = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4]

def signed_reload(port, secret, nonce_tag):
    path = "/admin/reload_data"
    body = json.dumps({"operator": "shared_e2e"})
    ts = str(int(time.time()))
    nonce = f"sh-{nonce_tag}-{ts}"
    body_hash = hashlib.sha256(body.encode("utf-8")).hexdigest()
    canonical = f"POST\n{path}\n\n{ts}\n{nonce}\n{body_hash}"
    sig = hmac.new(secret.encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256).hexdigest()
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}",
        data=body.encode("utf-8"),
        method="POST",
        headers={
            "content-type": "application/json",
            "x-timestamp": ts,
            "x-nonce": nonce,
            "x-signature": sig,
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status, resp.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8", errors="replace")

st_a, raw_a = signed_reload(port_a, secret_a, "reload-a")
assert st_a == 200, f"ws_a1 reload_data status={st_a} body={raw_a}"
assert json.loads(raw_a).get("ok") is True, f"ws_a1 reload_data failed: {raw_a}"
print("OK: ws_a1 reload_data 热载成功")

st_cross, raw_cross = signed_reload(port_b, secret_a, "cross-a-to-b")
assert st_cross in (401, 403), f"跨游戏 admin.secret 应鉴权失败，实际 status={st_cross} body={raw_cross}"
print(f"OK: A 游戏 admin.secret 签名访问 B 游戏 Center Admin 被拒绝（HTTP {st_cross}）")

st_b, raw_b = signed_reload(port_b, secret_b, "reload-b")
assert st_b == 200 and json.loads(raw_b).get("ok") is True, f"ws_b1 reload_data failed: status={st_b} body={raw_b}"
print("OK: ws_b1 使用自身 admin.secret 访问 Center Admin 成功")
PY

probe_wss_echo "/g/${APP_A}/area_1/ws" "Marker-A1-Hot"
probe_wss_echo "/g/${APP_A}/area_2/ws" "Marker-A2"

printf '[Shared-E2E 5/6] 验证监控隔离（Prometheus skynet.node + Loki container + Grafana $container）...\n'
python3 - "$INFRA_BIND_HOST" "$PROM_PORT" "$LOKI_PORT" "$GRAFANA_PORT" "$GRAFANA_PW" "$APP_A" "$APP_A_SLUG" "$APP_B" "$APP_B_SLUG" <<'PY'
import base64, json, sys, time, urllib.parse, urllib.request

host, pport, lport, gport, gpw, app_a, slug_a, app_b, slug_b = (
    sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]),
    sys.argv[5], sys.argv[6], sys.argv[7], sys.argv[8], sys.argv[9],
)

expected_nodes = {
    f"{app_a}-1-gate", f"{app_a}-1-game", f"{app_a}-1-center",
    f"{app_a}-2-gate", f"{app_a}-2-game", f"{app_a}-2-center",
    f"{app_b}-1-gate", f"{app_b}-1-game", f"{app_b}-1-center",
}

deadline = time.time() + 65
seen_nodes = set()
while time.time() < deadline:
    url = f"http://{host}:{pport}/api/v1/query?" + urllib.parse.urlencode({"query": 'up{job="skynet"}'})
    with urllib.request.urlopen(url, timeout=5) as r:
        data = json.loads(r.read().decode("utf-8"))
    seen_nodes = {
        item["metric"].get("node", "")
        for item in data.get("data", {}).get("result", [])
        if item.get("value", [None, "0"])[1] == "1"
    }
    if expected_nodes.issubset(seen_nodes):
        break
    time.sleep(2)
missing_nodes = sorted(expected_nodes - seen_nodes)
assert not missing_nodes, f"Prometheus 缺少预期 skynet.node 指标: {missing_nodes} (seen={sorted(seen_nodes)})"
print("OK: Prometheus 按新 skynet.node 区分全部 9 个节点")

expected_containers = {
    f"dev-{slug_a}-1-game-1",
    f"dev-{slug_a}-2-game-1",
    f"dev-{slug_b}-1-game-1",
}
deadline = time.time() + 45
seen_containers = set()
while time.time() < deadline:
    url = f"http://{host}:{lport}/loki/api/v1/label/container/values"
    with urllib.request.urlopen(url, timeout=5) as r:
        data = json.loads(r.read().decode("utf-8"))
    seen_containers = set(data.get("data") or [])
    if expected_containers.issubset(seen_containers):
        break
    time.sleep(2)
missing_c = sorted(expected_containers - seen_containers)
assert not missing_c, f"Loki 缺少预期容器日志标签: {missing_c} (seen={sorted(seen_containers)})"

target_c = f"dev-{slug_a}-1-game-1"
q_url = f"http://{host}:{lport}/loki/api/v1/query_range?" + urllib.parse.urlencode({
    "query": f'{{container="{target_c}"}}',
    "limit": "5",
})
with urllib.request.urlopen(q_url, timeout=5) as r:
    qdata = json.loads(r.read().decode("utf-8"))
streams = qdata.get("data", {}).get("result") or []
assert len(streams) >= 1, f"Loki 按 container={target_c} 查询无结果"
for st in streams:
    assert st["stream"].get("container") == target_c
print("OK: Loki 按 container 标签区分各游戏大区日志")

auth_b64 = base64.b64encode(f"admin:{gpw}".encode("utf-8")).decode("ascii")
greq = urllib.request.Request(
    f"http://{host}:{gport}/api/dashboards/uid/skynet-game-overview",
    headers={"Authorization": f"Basic {auth_b64}"},
)
with urllib.request.urlopen(greq, timeout=5) as r:
    dash = json.loads(r.read().decode("utf-8"))["dashboard"]
tpl_vars = {v["name"]: v for v in dash.get("templating", {}).get("list", [])}
assert "container" in tpl_vars, "Grafana 实载看板缺少 $container 变量"
logs_panel = [p for p in dash.get("panels", []) if p.get("type") == "logs"][0]
assert 'container=~"$container"' in logs_panel["targets"][0]["expr"]
print("OK: Grafana 实载看板 $container 变量与日志筛选核验通过")
PY

printf '[Shared-E2E 6/6] 验证公共设施复用（%s/1 console、重启、gate-remove、down 不影响其他区与公共容器）...\n' "$APP_B"
console_out=$(make -C "$WS_B1/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" console NODE=game CMD=list)
printf '%s\n' "$console_out" | grep -q 'login'

FRAMEWORK_DIR="$SKYNET_GAME_DIR" sh "$WS_B1/server/deploy/run.sh" dev stop
env -u INGRESS_HOME OFFLINE=1 make -C "$WS_B1/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" FW_IMAGE_TAG="$FW_TAG" up
INGRESS_HOME="$ING_HOME" INGRESS_FILE_OWNER="$INGRESS_FILE_OWNER" INGRESS_FILE_GROUP="$INGRESS_FILE_GROUP" \
    INGRESS_SSL_CAFILE="$CERT_DIR/shared.crt" \
    sh "$CTL_SH" gate-remove "$APP_B" 1 gate "${GATE_B1_IP}:19100"
docker network disconnect "dev-${APP_B_SLUG}-1_default" "$APISIX_C"
make -C "$WS_B1/server" FRAMEWORK_DIR="$SKYNET_GAME_DIR" down

probe_wss_echo "/g/${APP_A}/area_1/ws" "Marker-A1-Hot"
probe_wss_echo "/g/${APP_A}/area_2/ws" "Marker-A2"

INFRA_AFTER="$TMP_DIR/infra_after.txt"
capture_infra_state "$INFRA_AFTER"
diff -u "$INFRA_SNAPSHOT" "$INFRA_AFTER"

printf '共享开发环境真实联调 E2E 验收全部通过（公共设施零重启复用 + 双工作空间配表热载隔离 + 3 区真实 WSS 路径/业务/错路隔离 + Prometheus/Loki/Grafana/APISIX 私钥权限核验）\n'
