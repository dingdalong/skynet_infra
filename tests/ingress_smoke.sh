#!/bin/sh
# 真实容器端到端接入层验收（跨仓联调：make test-ingress）：
# 需要外部传入 SKYNET_GAME_DIR 与已构建好的三节点镜像 GATE_IMAGE / GAME_IMAGE / CENTER_IMAGE。
set -eu

SCRIPT_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
INFRA_ROOT=$(CDPATH= cd -P "$SCRIPT_DIR/.." && pwd)
INGRESS_DIR="$INFRA_ROOT/ingress"
CTL_SH="$INGRESS_DIR/apisix-ctl.sh"

: "${SKYNET_GAME_DIR:?缺少 SKYNET_GAME_DIR（指向 skynet_game 仓库目录）}"
SKYNET_GAME_DIR=$(CDPATH= cd -P "$SKYNET_GAME_DIR" && pwd)
WS_LIB_DIR="$SKYNET_GAME_DIR/server/tests/lib"
if [ ! -f "$WS_LIB_DIR/ws_client.py" ]; then
    printf '找不到游戏仓共用探针库: %s/ws_client.py\n' "$WS_LIB_DIR" >&2
    exit 1
fi

APISIX_IMAGE="${APISIX_IMAGE:-apache/apisix:3.21.0-debian}"
MONGO_IMAGE="${MONGO_TEST_IMAGE:-mongo:8.0}"
REDIS_IMAGE="${REDIS_TEST_IMAGE:-redis:7.2}"
: "${GATE_IMAGE:?缺少 GATE_IMAGE，请先构建游戏三节点镜像并显式传入}"
: "${GAME_IMAGE:?缺少 GAME_IMAGE，请先构建游戏三节点镜像并显式传入}"
: "${CENTER_IMAGE:?缺少 CENTER_IMAGE，请先构建游戏三节点镜像并显式传入}"

for img in "$APISIX_IMAGE" "$MONGO_IMAGE" "$REDIS_IMAGE" "$GATE_IMAGE" "$GAME_IMAGE" "$CENTER_IMAGE"; do
    if ! docker image inspect "$img" >/dev/null 2>&1; then
        printf '缺少测试镜像: %s（请先拉取或构建对应镜像）\n' "$img" >&2
        exit 1
    fi
done

rand_hex() {
    od -An -N 6 -tx1 /dev/urandom | tr -d ' \n'
}

HOST_OS=$(uname -s)
HOST_UID=$(id -u)
HOST_GID=$(id -g)
INGRESS_FILE_OWNER=""
INGRESS_FILE_GROUP=""
APISIX_GROUP_ADD="636"
EXPECTED_JSON_MODE="600"
if [ "$HOST_OS" = "Linux" ]; then
    if [ "$HOST_UID" -eq 0 ]; then
        INGRESS_FILE_OWNER="636:636"
        EXPECTED_JSON_MODE="600"
    else
        INGRESS_FILE_GROUP="$HOST_GID"
        APISIX_GROUP_ADD="$HOST_GID"
        EXPECTED_JSON_MODE="640"
    fi
fi
export INGRESS_FILE_OWNER INGRESS_FILE_GROUP APISIX_GROUP_ADD

RUN_ID="sg-ingress-e2e-$(rand_hex)"
NET_NAME="${RUN_ID}-net"
TMP_DIR=$(mktemp -d /tmp/skynet-ingress-e2e.XXXXXX)
INGRESS_HOME="$TMP_DIR/ingress_home"
LIVE1_DIR="$TMP_DIR/live1"
LIVE2_DIR="$TMP_DIR/live2"
CERTS_WORK="$TMP_DIR/certs_work"
SECRETS_DIR="$TMP_DIR/secrets"
CFG_DIR="$TMP_DIR/cfg"
DATA_DIR="$TMP_DIR/data"

MONGO_C="${RUN_ID}-mongo"
REDIS_C="${RUN_ID}-redis"
GAME_C="${RUN_ID}-game1"
CENTER_C="${RUN_ID}-center"
GATE1_C="${RUN_ID}-gate1"
GATE2_C="${RUN_ID}-gate2"
APISIX1_C="${RUN_ID}-apisix1"
APISIX2_C="${RUN_ID}-apisix2"

cleanup() {
    rc=$?
    trap - EXIT
    if [ "$rc" -ne 0 ]; then
        for c in "$APISIX1_C" "$APISIX2_C" "$GATE1_C" "$GATE2_C" "$GAME_C" "$CENTER_C"; do
            if docker ps -a --format '{{.Names}}' | grep -qx "$c"; then
                printf '===== logs %s =====\n' "$c" >&2
                docker logs --tail 40 "$c" >&2 || true
            fi
        done
    fi
    for c in "$APISIX2_C" "$APISIX1_C" "$GATE2_C" "$GATE1_C" "$CENTER_C" "$GAME_C" "$REDIS_C" "$MONGO_C"; do
        docker rm -fv "$c" >/dev/null 2>&1 || true
    done
    docker network rm "$NET_NAME" >/dev/null 2>&1 || true
    rm -rf "$TMP_DIR"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$INGRESS_HOME" "$LIVE1_DIR" "$LIVE2_DIR" "$CERTS_WORK" "$SECRETS_DIR" "$CFG_DIR"
chmod 0755 "$TMP_DIR" "$LIVE1_DIR" "$LIVE2_DIR" "$SECRETS_DIR" "$CFG_DIR"
cp -R "$SKYNET_GAME_DIR/server/tests/fixtures/app/data" "$DATA_DIR"

MONGO_PW="ingress-mongo-pw-$(rand_hex)"
REDIS_PW="ingress-redis-pw-$(rand_hex)"
AUTH_SECRET="ingress-auth-secret-0123456789abcdef"
ADMIN_SECRET="ingress-admin-secret-0123456789abcdef"
printf '%s\n' "$MONGO_PW" > "$SECRETS_DIR/mongo.password"
printf '%s\n' "$REDIS_PW" > "$SECRETS_DIR/redis.password"
printf '%s\n' "$AUTH_SECRET" > "$SECRETS_DIR/auth.secret"
printf '%s\n' "$ADMIN_SECRET" > "$SECRETS_DIR/admin.secret"
chmod 0644 "$SECRETS_DIR"/*

cat > "$CFG_DIR/ingress_test.lua" <<'EOF'
local base = dofile("/opt/skynet/server/deploy/config/dev.lua")
base.gate.ws.trust_proxy = true
return base
EOF
cp "$CFG_DIR/ingress_test.lua" "$CFG_DIR/gate2_override.lua"
chmod 0644 "$CFG_DIR/ingress_test.lua" "$CFG_DIR/gate2_override.lua"

SNI="game.test"
CA_CRT="$CERTS_WORK/ca.crt"
CA_KEY="$CERTS_WORK/ca.key"
CERT1_CRT="$CERTS_WORK/cert1.crt"
CERT1_KEY="$CERTS_WORK/cert1.key"
CERT2_CRT="$CERTS_WORK/cert2.crt"
CERT2_KEY="$CERTS_WORK/cert2.key"

cat > "$CERTS_WORK/ca.ext" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
CN = IngressE2ECA
[v3_ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always,issuer
EOF
openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "$CA_KEY" -out "$CA_CRT" -days 365 -config "$CERTS_WORK/ca.ext" >/dev/null 2>&1

make_cert() {
    name=$1; san=$2; out_crt=$3; out_key=$4
    openssl ecparam -name prime256v1 -genkey -noout -out "$out_key" >/dev/null 2>&1
    openssl req -new -key "$out_key" -out "$CERTS_WORK/$name.csr" -subj "/CN=$SNI" >/dev/null 2>&1
    printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\nsubjectAltName=%s\n' "$san" > "$CERTS_WORK/$name.ext"
    openssl x509 -req -in "$CERTS_WORK/$name.csr" -CA "$CA_CRT" -CAkey "$CA_KEY" -CAcreateserial \
        -out "$out_crt" -days 30 -extfile "$CERTS_WORK/$name.ext" >/dev/null 2>&1
}

make_cert cert1 "DNS:$SNI" "$CERT1_CRT" "$CERT1_KEY"
make_cert cert2 "DNS:$SNI,DNS:*.wild.test" "$CERT2_CRT" "$CERT2_KEY"
CERT2_SHA256=$(openssl x509 -in "$CERT2_CRT" -noout -fingerprint -sha256 | sed 's/^.*=//' | tr '[:lower:]' '[:upper:]')

SUBNET_PREFIX=""
for _ in $(seq 1 20); do
    oct2=$((16 + ($(od -An -N 1 -tu1 /dev/urandom | tr -d ' ') % 15)))
    oct3=$((10 + ($(od -An -N 1 -tu1 /dev/urandom | tr -d ' ') % 230)))
    if docker network create --subnet "172.${oct2}.${oct3}.0/24" "$NET_NAME" >/dev/null 2>&1; then
        SUBNET_PREFIX="172.${oct2}.${oct3}"
        break
    fi
done
if [ -z "$SUBNET_PREFIX" ]; then
    echo "无法分配隔离测试子网" >&2
    exit 1
fi
GATE1_IP="${SUBNET_PREFIX}.11"
GATE2_IP="${SUBNET_PREFIX}.12"
GATE2_MOVE_IP="${SUBNET_PREFIX}.13"
GATE1_ADDR="${GATE1_IP}:19100"
GATE2_ADDR="${GATE2_IP}:19100"
GATE2_MOVE_ADDR="${GATE2_MOVE_IP}:19100"

echo "[Scenario 1] 空目录 render --init + 证书导入 + 权限核验 + 双 APISIX 空路由冷启..."
INGRESS_HOME="$INGRESS_HOME" sh "$CTL_SH" render --init
INGRESS_HOME="$INGRESS_HOME" sh "$CTL_SH" ssl-set main "$CERT1_CRT" "$CERT1_KEY" "$SNI" --render-only
INGRESS_HOME="$INGRESS_HOME" sh "$CTL_SH" render --out-dir "$LIVE1_DIR"
INGRESS_HOME="$INGRESS_HOME" sh "$CTL_SH" render --out-dir "$LIVE2_DIR"

file_mode() {
    python3 -c 'import os, stat, sys; print(format(stat.S_IMODE(os.stat(sys.argv[1]).st_mode), "o"))' "$1"
}
actual_mode=$(file_mode "$LIVE1_DIR/apisix.json")
if [ "$actual_mode" != "$EXPECTED_JSON_MODE" ]; then
    printf '断言失败: apisix.json 权限期望 %s，实际 %s\n' "$EXPECTED_JSON_MODE" "$actual_mode" >&2
    exit 1
fi

if [ "$HOST_OS" = Linux ]; then
    PERM_TEST_DIR="$TMP_DIR/perm_640_check"
    mkdir -p "$PERM_TEST_DIR"
    chmod 0755 "$PERM_TEST_DIR"
    INGRESS_HOME="$INGRESS_HOME" INGRESS_FILE_OWNER="" INGRESS_FILE_GROUP="$HOST_GID" APISIX_GROUP_ADD="$HOST_GID" \
        sh "$CTL_SH" render --out-dir "$PERM_TEST_DIR" >/dev/null
    perm640_mode=$(file_mode "$PERM_TEST_DIR/apisix.json")
    if [ "$perm640_mode" != "640" ]; then
        printf '断言失败: 属组模式 apisix.json 权限期望 640，实际 %s\n' "$perm640_mode" >&2
        exit 1
    fi
    docker run --rm --group-add "$HOST_GID" \
        -v "$PERM_TEST_DIR:/opt/apisix-live:ro" \
        --entrypoint /bin/sh "$APISIX_IMAGE" -c 'head -c 1 /opt/apisix-live/apisix.json >/dev/null'
    rm -rf "$PERM_TEST_DIR"
fi

docker run -d --name "$MONGO_C" --network "$NET_NAME" --network-alias mongo \
    -e MONGO_INITDB_ROOT_USERNAME=root -e "MONGO_INITDB_ROOT_PASSWORD=$MONGO_PW" \
    "$MONGO_IMAGE" >/dev/null

docker run -d --name "$REDIS_C" --network "$NET_NAME" --network-alias redis \
    "$REDIS_IMAGE" redis-server --save "" --appendonly no --requirepass "$REDIS_PW" >/dev/null

wait_mongo() {
    for _ in $(seq 1 90); do
        if docker exec "$MONGO_C" sh -c 'test "$(cat /proc/1/comm)" = mongod && mongosh --quiet --eval "quit(db.runCommand({ping:1}).ok ? 0 : 1)"' >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    echo "MongoDB 启动超时" >&2; exit 1
}
wait_redis() {
    for _ in $(seq 1 60); do
        if docker exec "$REDIS_C" sh -c "REDISCLI_AUTH='$REDIS_PW' redis-cli ping | grep -qx PONG" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.2
    done
    echo "Redis 启动超时" >&2; exit 1
}
wait_mongo
wait_redis

docker run -d --name "$GAME_C" --network "$NET_NAME" --network-alias game_1 \
    -e SKYNET_CFG_OVERRIDE=/opt/test-cfg/ingress_test.lua \
    -e APP_NAME=skynet_game -e AREA_ID=1 -e NODE_NAME=game_1 -e CLUSTER_ADVERTISE_ADDR=game_1:19002 \
    -e MONGO_HOST=mongo -e MONGO_USERNAME=root -e MONGO_ROOT_PASSWORD_FILE=/run/secrets/mongo.password \
    -e REDIS_HOST=redis -e REDIS_PASSWORD_FILE=/run/secrets/redis.password \
    -e AUTH_SECRET_FILE=/run/secrets/auth.secret \
    -v "$CFG_DIR:/opt/test-cfg:ro" \
    -v "$SECRETS_DIR:/run/secrets:ro" \
    -v "$DATA_DIR:/opt/skynet/data:ro" \
    "$GAME_IMAGE" >/dev/null

docker run -d --name "$CENTER_C" --network "$NET_NAME" --network-alias center \
    -p 127.0.0.1:0:19203 \
    -e SKYNET_CFG_OVERRIDE=/opt/test-cfg/ingress_test.lua \
    -e APP_NAME=skynet_game -e AREA_ID=1 -e NODE_NAME=center -e CLUSTER_ADVERTISE_ADDR=center:19003 \
    -e MONGO_HOST=mongo -e MONGO_USERNAME=root -e MONGO_ROOT_PASSWORD_FILE=/run/secrets/mongo.password \
    -e REDIS_HOST=redis -e REDIS_PASSWORD_FILE=/run/secrets/redis.password \
    -e ADMIN_SECRET_FILE=/run/secrets/admin.secret \
    -v "$CFG_DIR:/opt/test-cfg:ro" \
    -v "$SECRETS_DIR:/run/secrets:ro" \
    -v "$DATA_DIR:/opt/skynet/data:ro" \
    "$CENTER_IMAGE" >/dev/null

wait_skynet_health() {
    cname=$1; port=$2
    for _ in $(seq 1 90); do
        if docker exec "$cname" ../skynet_base/bin/lua ../skynet_base/deploy/healthcheck.lua "$port" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    printf '等待节点健康超时: %s:%s\n' "$cname" "$port" >&2
    exit 1
}

wait_skynet_health "$GAME_C" 19202
wait_skynet_health "$CENTER_C" 19203

wait_gate_ws_listening() {
    cname=$1
    for _ in $(seq 1 90); do
        if docker exec "$cname" ../skynet_base/bin/lua -e '
package.cpath = "../skynet_base/luaclib/?.so;" .. package.cpath
local s = require("posix.sys.socket")
local u = require("posix.unistd")
local fd = assert(s.socket(s.AF_INET, s.SOCK_STREAM, 0))
assert(s.connect(fd, { family = s.AF_INET, addr = "127.0.0.1", port = 19201 }))
assert(s.send(fd, "GET /metrics HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n"))
local parts = {}
while true do
    local c = s.recv(fd, 4096)
    if not c or c == "" then break end
    parts[#parts + 1] = c
end
u.close(fd)
local body = "\n" .. table.concat(parts) .. "\n"
os.exit(body:match("\ngate_ws_listening[^\n]-%s+1[%.\r\n]") and 0 or 1)
' >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    printf '等待 gate WS 监听开放超时: %s\n' "$cname" >&2
    exit 1
}

docker run -d --name "$GATE1_C" --network "$NET_NAME" --network-alias gate_1 --ip "$GATE1_IP" \
    -p 127.0.0.1:0:19100 \
    -e SKYNET_CFG_OVERRIDE=/opt/test-cfg/ingress_test.lua \
    -e APP_NAME=skynet_game -e AREA_ID=1 -e NODE_NAME=gate_1 -e CLUSTER_ADVERTISE_ADDR=gate_1:19001 \
    -e REDIS_HOST=redis -e REDIS_PASSWORD_FILE=/run/secrets/redis.password \
    -v "$CFG_DIR:/opt/test-cfg:ro" \
    -v "$SECRETS_DIR:/run/secrets:ro" \
    "$GATE_IMAGE" >/dev/null

docker run -d --name "$GATE2_C" --network "$NET_NAME" --network-alias gate_2 --ip "$GATE2_IP" \
    -e SKYNET_CFG_OVERRIDE=/opt/test-cfg/gate2_override.lua \
    -e APP_NAME=skynet_game -e AREA_ID=1 -e NODE_NAME=gate_2 -e CLUSTER_ADVERTISE_ADDR=gate_2:19001 \
    -e REDIS_HOST=redis -e REDIS_PASSWORD_FILE=/run/secrets/redis.password \
    -v "$CFG_DIR:/opt/test-cfg:ro" \
    -v "$SECRETS_DIR:/run/secrets:ro" \
    "$GATE_IMAGE" >/dev/null

wait_skynet_health "$GATE1_C" 19201
wait_skynet_health "$GATE2_C" 19201
wait_gate_ws_listening "$GATE1_C"
wait_gate_ws_listening "$GATE2_C"

docker run -d --name "$APISIX1_C" --network "$NET_NAME" \
    --group-add "$APISIX_GROUP_ADD" \
    -p 127.0.0.1:0:9443 \
    --entrypoint /bin/sh \
    -v "$INGRESS_DIR/config.yaml:/usr/local/apisix/conf/config.yaml:ro" \
    -v "$INGRESS_DIR/entrypoint.sh:/opt/apisix-entrypoint.sh:ro" \
    -v "$LIVE1_DIR:/opt/apisix-live:ro" \
    "$APISIX_IMAGE" /opt/apisix-entrypoint.sh >/dev/null

docker run -d --name "$APISIX2_C" --network "$NET_NAME" \
    --group-add "$APISIX_GROUP_ADD" \
    -p 127.0.0.1:0:9443 \
    --entrypoint /bin/sh \
    -v "$INGRESS_DIR/config.yaml:/usr/local/apisix/conf/config.yaml:ro" \
    -v "$INGRESS_DIR/entrypoint.sh:/opt/apisix-entrypoint.sh:ro" \
    -v "$LIVE2_DIR:/opt/apisix-live:ro" \
    "$APISIX_IMAGE" /opt/apisix-entrypoint.sh >/dev/null

wait_apisix_ready() {
    cname=$1
    for _ in $(seq 1 40); do
        if docker exec "$cname" /bin/bash -c "exec 3<>/dev/tcp/127.0.0.1/9091 && printf 'GET /apisix/prometheus/metrics HTTP/1.0\r\nHost: localhost\r\n\r\n' >&3 && head -n 1 <&3 | grep -q ' 200 '" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    printf '等待 APISIX 就绪超时: %s\n' "$cname" >&2
    exit 1
}
wait_apisix_ready "$APISIX1_C"
wait_apisix_ready "$APISIX2_C"

APISIX1_PORT=$(docker port "$APISIX1_C" 9443/tcp | head -n 1 | sed 's/^.*://')
APISIX2_PORT=$(docker port "$APISIX2_C" 9443/tcp | head -n 1 | sed 's/^.*://')
GATE1_DIRECT_PORT=$(docker port "$GATE1_C" 19100/tcp | head -n 1 | sed 's/^.*://')
CENTER_ADMIN_PORT=$(docker port "$CENTER_C" 19203/tcp | head -n 1 | sed 's/^.*://')
APISIX1_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$APISIX1_C")

cat > "$INGRESS_HOME/state/hosts.list" <<EOF
local name=apisix-1 live=$LIVE1_DIR container=$APISIX1_C tls=127.0.0.1:$APISIX1_PORT
local name=apisix-2 live=$LIVE2_DIR container=$APISIX2_C tls=127.0.0.1:$APISIX2_PORT
EOF

INGRESS_HOME="$INGRESS_HOME" INGRESS_SSL_CAFILE="$CA_CRT" sh "$CTL_SH" status
echo "  OK: 空名单冷启动、0600/0640 挂载可读性与 status 全量核验通过"

PROBE_CFG="$TMP_DIR/probe_cfg.json"
python3 - "$PROBE_CFG" \
    "$CTL_SH" "$CA_CRT" "$APISIX1_PORT" "$APISIX2_PORT" \
    "$APISIX1_C" "$APISIX2_C" "$APISIX1_IP" "$GAME_C" "$GATE1_C" "$GATE2_C" \
    "$GATE1_ADDR" "$GATE2_ADDR" "$GATE2_MOVE_IP" "$GATE2_MOVE_ADDR" "$GATE1_DIRECT_PORT" \
    "$MONGO_C" "$MONGO_PW" "$REDIS_C" "$REDIS_PW" \
    "$CENTER_ADMIN_PORT" "$ADMIN_SECRET" "$SNI" "$INGRESS_HOME" "$LIVE1_DIR" \
    "$CERT2_CRT" "$CERT2_KEY" "$CERT2_SHA256" \
    "$INGRESS_DIR/config.yaml" "$INGRESS_DIR/entrypoint.sh" "$APISIX_IMAGE" \
    "$CFG_DIR" "$SECRETS_DIR" "$NET_NAME" "$GATE_IMAGE" \
    "$APISIX_GROUP_ADD" "$EXPECTED_JSON_MODE" <<'PY'
import json, sys
from pathlib import Path
keys = [
    "ctl_sh", "ca_crt", "apisix1_port", "apisix2_port",
    "apisix1_container", "apisix2_container", "apisix1_ip", "game_container",
    "gate1_container", "gate2_container",
    "gate1_addr", "gate2_addr", "gate2_move_ip", "gate2_move_addr", "gate1_direct_port",
    "mongo_container", "mongo_pw", "redis_container", "redis_pw",
    "center_admin_port", "admin_secret", "sni", "ingress_home", "live1_dir",
    "cert2_crt", "cert2_key", "cert2_sha256",
    "config_yaml", "entrypoint_sh", "apisix_image",
    "cfg_dir", "secrets_dir", "net_name", "gate_image",
    "apisix_group_add", "expected_json_mode",
]
Path(sys.argv[1]).write_text(json.dumps(dict(zip(keys, sys.argv[2:])), indent=2), encoding="utf-8")
PY

PYTHONPATH="$WS_LIB_DIR" python3 -B "$SCRIPT_DIR/ingress_probe.py" "$PROBE_CFG"
