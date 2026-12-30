#!/bin/sh
# APISIX Standalone JSON 统一运维入口（路由清单 + 证书合成、校验、逐台灰度分发与回滚熔断）。
set -eu
DIR=$(cd "$(dirname "$0")" && pwd)
exec python3 -B "$DIR/apisix_ctl.py" "$@"
