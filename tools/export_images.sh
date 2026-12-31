#!/bin/sh
# 离线镜像导出工具（供 Makefile export-data / export-ingress / export-monitoring 复用）：
# - 先 docker save -o 写临时 tar，确认退出码为 0 后再压缩，杜绝管道掩盖 docker save 失败；
# - 归档与 manifest 两个临时文件全部生成成功后才先后原子 mv 替换正式文件，杜绝中途失败留下新归档配旧清单；
# - --monitoring 模式先清理宿主机 5 个监控镜像变量再加载 monitoring/images.env，防宿主机覆盖钉死版本。
set -eu

SCRIPT_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
INFRA_ROOT=$(CDPATH= cd -P "$SCRIPT_DIR/.." && pwd)

usage() {
    printf '用法:\n' >&2
    printf '  sh tools/export_images.sh <输出归档路径> <镜像1> [镜像2...]\n' >&2
    printf '  sh tools/export_images.sh --monitoring <输出归档路径>\n' >&2
    exit 2
}

if [ -n "${IMAGE_PREFIX:-}" ]; then
    case "$IMAGE_PREFIX" in
        */) ;;
        *)
            printf '错误: IMAGE_PREFIX 非空时必须以 / 结尾（例如 harbor.internal/infra/），当前值: %s\n' "$IMAGE_PREFIX" >&2
            exit 1
            ;;
    esac
fi

if [ "${1:-}" = "--monitoring" ]; then
    [ $# -eq 2 ] || usage
    output=$2
    unset PROMETHEUS_IMAGE ALERTMANAGER_IMAGE ALLOY_IMAGE LOKI_IMAGE GRAFANA_IMAGE
    # shellcheck source=../monitoring/images.env
    . "$INFRA_ROOT/monitoring/images.env"
    img_prefix="${IMAGE_PREFIX:-}"
    set -- \
        "${img_prefix}${PROMETHEUS_IMAGE}" \
        "${img_prefix}${ALERTMANAGER_IMAGE}" \
        "${img_prefix}${ALLOY_IMAGE}" \
        "${img_prefix}${LOKI_IMAGE}" \
        "${img_prefix}${GRAFANA_IMAGE}"
else
    [ $# -ge 2 ] || usage
    output=$1
    shift
fi

plat="${EXPORT_PLATFORM:-}"
for img in "$@"; do
    cur_plat=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$img" 2>/dev/null || true)
    if [ -z "$cur_plat" ] || { [ -n "$plat" ] && [ "$cur_plat" != "$plat" ]; }; then
        if [ "${OFFLINE:-0}" = "1" ] || [ "${OFFLINE:-0}" = "true" ]; then
            printf '缺少待导出的镜像：%s（平台=%s）\n' "$img" "${plat:-host}" >&2
            exit 1
        fi
        if [ -n "$plat" ]; then
            docker pull --platform "$plat" "$img"
        else
            docker pull "$img"
        fi
    fi
done

mkdir -p "$(dirname "$output")"
tmp_tar="${output}.tar.tmp.$$"
tmp_out="${output}.tmp.$$"
manifest="${output}.manifest.txt"
tmp_manifest="${manifest}.tmp.$$"
trap 'rm -f "$tmp_tar" "$tmp_out" "$tmp_manifest"' EXIT INT TERM

case "$output" in
    *.gz)
        docker save -o "$tmp_tar" "$@"
        gzip -c "$tmp_tar" > "$tmp_out"
        rm -f "$tmp_tar"
        ;;
    *)
        docker save -o "$tmp_out" "$@"
        ;;
esac

{
    printf 'created_at=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'export_platform=%s\n' "${plat:-host}"
    for img in "$@"; do
        p=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$img")
        id=$(docker image inspect --format '{{.Id}}' "$img")
        printf 'image=%s platform=%s id=%s\n' "$img" "$p" "$id"
    done
} > "$tmp_manifest"

mv -f "$tmp_out" "$output"
mv -f "$tmp_manifest" "$manifest"
trap - EXIT INT TERM

printf '已导出离线镜像包：%s\n清单文件：%s\n' "$output" "$manifest"
