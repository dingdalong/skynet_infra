#!/bin/sh
# APISIX Standalone JSON 启动入口：
# 1. 强校验 /opt/apisix-live/apisix.json 存在、非空且可读；
# 2. 使用镜像内置 resty/cjson 校验 apisix.json 为合法 JSON 对象且包含非空 routes 数组，防截断/损坏文件假健康启动；
# 3. 经目录软链挂载 /usr/local/apisix/conf/apisix.json -> /opt/apisix-live/apisix.json，支持宿主机原子 mv 热重载。
set -eu

LIVE_DIR="${APISIX_LIVE_DIR:-/opt/apisix-live}"
LIVE_JSON="$LIVE_DIR/apisix.json"
CONF_JSON="/usr/local/apisix/conf/apisix.json"

if [ ! -e "$LIVE_JSON" ]; then
    printf '错误: 缺少 %s。请先执行 apisix-ctl.sh render --init（或 render）生成配置后再启动 APISIX。\n' "$LIVE_JSON" >&2
    exit 1
fi
if ! head -c 1 "$LIVE_JSON" >/dev/null 2>&1; then
    cur_uid=$(id -u)
    printf '错误: 无法读取 %s（当前容器 uid=%s），请确认目录与文件对容器可读（建议目录 0755、文件 0644）。\n' "$LIVE_JSON" "$cur_uid" >&2
    exit 1
fi
if [ ! -s "$LIVE_JSON" ]; then
    printf '错误: %s 为空文件，拒绝启动。\n' "$LIVE_JSON" >&2
    exit 1
fi

# 校验 apisix.json 为完整合法 JSON 且含非空 routes 数组，避免损坏配置空路由启动。
LIVE_JSON_CHECK="$LIVE_JSON" /usr/bin/resty -e '
local cjson = require("cjson")
local path = assert(os.getenv("LIVE_JSON_CHECK"))
local f, err = io.open(path, "r")
if not f then
    io.stderr:write("错误: 打开 " .. path .. " 失败: " .. tostring(err) .. "\n")
    os.exit(1)
end
local raw = f:read("*a")
f:close()
local ok, doc = pcall(cjson.decode, raw)
if not ok or type(doc) ~= "table" then
    io.stderr:write("错误: " .. path .. " 不是合法 JSON 对象: " .. tostring(doc) .. "\n")
    os.exit(1)
end
if type(doc.routes) ~= "table" or #doc.routes < 1 then
    io.stderr:write("错误: " .. path .. " 缺少非空 routes 数组，拒绝空路由启动\n")
    os.exit(1)
end
'

ln -sf "$LIVE_JSON" "$CONF_JSON"
export APISIX_STAND_ALONE=true
exec /docker-entrypoint.sh docker-start
