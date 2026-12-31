#!/bin/sh
# 单目录离线校验监控栈：
# - 校验 prometheus.yml 与全部 rules/tests（host / skynet / game）、alertmanager.yml、loki.yml、config.alloy、Grafana 看板 JSON；
# - 经 run.sh 渲染监控清单（同时覆盖默认目录与外部 --project-dir），断言全部程序侧挂载源均落在 INFRA_ROOT/monitoring 下。
set -eu

mon_dir=$(CDPATH= cd -P "$(dirname "$0")" && pwd)
infra_root=$(CDPATH= cd -P "$mon_dir/.." && pwd)
run_sh="$infra_root/run.sh"

unset PROMETHEUS_IMAGE ALERTMANAGER_IMAGE ALLOY_IMAGE LOKI_IMAGE GRAFANA_IMAGE
# shellcheck source=images.env
. "$mon_dir/images.env"

if [ -n "${IMAGE_PREFIX:-}" ]; then
    case "$IMAGE_PREFIX" in
        */) ;;
        *)
            printf '错误: IMAGE_PREFIX 非空时必须以 / 结尾（例如 harbor.internal/infra/），当前值: %s\n' "$IMAGE_PREFIX" >&2
            exit 1
            ;;
    esac
    PROMETHEUS_IMAGE="${IMAGE_PREFIX}${PROMETHEUS_IMAGE}"
    ALERTMANAGER_IMAGE="${IMAGE_PREFIX}${ALERTMANAGER_IMAGE}"
    ALLOY_IMAGE="${IMAGE_PREFIX}${ALLOY_IMAGE}"
    LOKI_IMAGE="${IMAGE_PREFIX}${LOKI_IMAGE}"
    GRAFANA_IMAGE="${IMAGE_PREFIX}${GRAFANA_IMAGE}"
fi

is_truthy() {
    case "${1:-}" in
        1|true|TRUE|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

ensure_image() {
    img=$1
    if docker image inspect "$img" >/dev/null 2>&1; then
        return 0
    fi
    if is_truthy "${OFFLINE:-0}"; then
        printf '缺少离线监控镜像：%s（请先执行 make export-monitoring 并在目标机导入）\n' "$img" >&2
        exit 1
    fi
    if [ -n "${BUILD_PLATFORM:-}" ]; then
        docker pull --platform "$BUILD_PLATFORM" "$img"
    else
        docker pull "$img"
    fi
}

ensure_image "$PROMETHEUS_IMAGE"
ensure_image "$ALERTMANAGER_IMAGE"
ensure_image "$ALLOY_IMAGE"
ensure_image "$LOKI_IMAGE"

# 1. Prometheus 主配置与全部规则语法检查（单目录 /etc/prometheus/rules/*.yml）
docker run --rm --network none \
    --entrypoint promtool \
    --mount "type=bind,src=$mon_dir/prometheus/prometheus.yml,dst=/etc/prometheus/prometheus.yml,readonly" \
    --mount "type=bind,src=$mon_dir/prometheus/rules,dst=/etc/prometheus/rules,readonly" \
    "$PROMETHEUS_IMAGE" \
    check config /etc/prometheus/prometheus.yml

# 2. Prometheus 告警规则单测（host / skynet / game）
test_args=""
for f in "$mon_dir"/prometheus/tests/*.test.yml; do
    [ -f "$f" ] || continue
    test_args="$test_args /work/tests/$(basename "$f")"
done
if [ -z "$test_args" ]; then
    printf '错误: %s/prometheus/tests 下未找到 *.test.yml 单测文件\n' "$mon_dir" >&2
    exit 1
fi
printf '运行 Prometheus 规则单测...\n'
# shellcheck disable=SC2086
docker run --rm --network none \
    --entrypoint promtool \
    --mount "type=bind,src=$mon_dir/prometheus,dst=/work,readonly" \
    "$PROMETHEUS_IMAGE" \
    test rules $test_args

# 3. Alertmanager 默认开发配置校验
docker run --rm --network none \
    --entrypoint amtool \
    --mount "type=bind,src=$mon_dir/alertmanager/alertmanager.yml,dst=/etc/alertmanager/alertmanager.yml,readonly" \
    "$ALERTMANAGER_IMAGE" \
    check-config /etc/alertmanager/alertmanager.yml

# 4. Loki 配置校验
docker run --rm --network none \
    --mount "type=bind,src=$mon_dir/loki/loki.yml,dst=/etc/loki/loki.yml,readonly" \
    "$LOKI_IMAGE" \
    -config.file=/etc/loki/loki.yml -verify-config

# 5. Grafana Alloy 配置校验与 app/area 标签提取正则回归测试（覆盖单字符 APP_NAME）
docker run --rm --network none \
    -e PROMETHEUS_REMOTE_WRITE_URL="http://127.0.0.1:9090/api/v1/write" \
    -e LOKI_PUSH_URL="http://127.0.0.1:3100/loki/api/v1/push" \
    -e ALLOY_HOST_INSTANCE="check-host" \
    --mount "type=bind,src=$mon_dir/alloy/config.alloy,dst=/etc/alloy/config.alloy,readonly" \
    "$ALLOY_IMAGE" \
    validate /etc/alloy/config.alloy

python3 - "$mon_dir/alloy/config.alloy" <<'PY'
import pathlib
import re
import sys

alloy_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
# 匹配 metrics 与 logs 共 4 处提取 app / area 的 relabel 正则
rule_re = re.compile(
    r'regex\s*=\s*"([^"]+)"\s*\n\s*target_label\s*=\s*"(app|area)"\s*\n\s*replacement\s*=\s*"\$(1|2)"'
)
matches = rule_re.findall(alloy_text)
assert len(matches) == 4, f"期望 config.alloy 包含 4 处 app/area 提取正则，实际={len(matches)}"
assert sum(1 for _, lbl, _ in matches if lbl == "app") == 2, f"期望 2 处 app 提取规则，实际={matches}"
assert sum(1 for _, lbl, _ in matches if lbl == "area") == 2, f"期望 2 处 area 提取规则，实际={matches}"
for pattern, label, grp in matches:
    compiled = re.compile(pattern)
    for sample, exp_app, exp_area in (
        ("a-1-game", "a", "1"),
        ("demo_x-23-center", "demo_x", "23"),
    ):
        m = compiled.match(sample)
        assert m is not None, f"Alloy {label} 正则未匹配合法节点标签 {sample!r}: {pattern}"
        expected = exp_app if label == "app" else exp_area
        assert m.group(int(grp)) == expected, f"Alloy {label} 提取错误 {sample!r}: got={m.group(int(grp))!r}"
    for bad in ("3-1-game", "a-0-gate", "A-1-game"):
        assert compiled.match(bad) is None, f"Alloy {label} 正则误匹配非法节点标签 {bad!r}: {pattern}"
print("Alloy app/area 标签提取正则回归测试通过（含单字符 APP_NAME）")
PY

# 6. Grafana 看板 JSON 语法、UID 唯一性与关键面板结构校验
python3 - "$mon_dir/grafana/dashboards" <<'PY'
import json
import pathlib
import sys

dash_dir = pathlib.Path(sys.argv[1])
seen_uids = {}
checked = 0

for path in sorted(dash_dir.glob("*.json")):
    data = json.loads(path.read_text(encoding="utf-8"))
    assert isinstance(data, dict), f"{path}: 顶层必须是 JSON Object"
    title = data.get("title")
    uid = data.get("uid")
    panels = data.get("panels")
    assert isinstance(title, str) and title.strip(), f"{path}: 缺少非空 title"
    assert isinstance(uid, str) and uid.strip(), f"{path}: 缺少非空 uid"
    assert isinstance(panels, list) and len(panels) > 0, f"{path}: panels 必须为非空数组"
    if uid in seen_uids:
        raise AssertionError(f"重复的 Grafana 看板 uid={uid}: {seen_uids[uid]} 与 {path}")
    seen_uids[uid] = str(path)

    if path.name != "host-containers.json":
        assert all(link["includeVars"] for link in data["links"] if link["type"] == "dashboards")
        for panel in panels:
            for target in panel.get("targets", []):
                expr = target.get("expr", "")
                if path.name != "overview.json" or "ALERTS{" in expr or panel["type"] == "logs":
                    assert 'app=~"$app"' in expr and 'area=~"$area"' in expr, (path, expr)
    panel_ids = set()
    for panel in panels:
        pid = panel.get("id")
        assert isinstance(pid, int) and not isinstance(pid, bool), f"{path}: panel 缺少整数 id"
        assert pid not in panel_ids, f"{path}: 重复 panel id={pid}"
        panel_ids.add(pid)

    if path.name == "game-overview.json":
        vars_by_name = {v["name"]: v for v in data.get("templating", {}).get("list", [])}
        for req_var in ("app", "area", "container"):
            assert req_var in vars_by_name, f"game-overview.json 缺少 ${req_var} 模板变量"
        assert vars_by_name["container"]["datasource"]["uid"] == "loki"
        logs_panels = [p for p in panels if p.get("type") == "logs"]
        assert len(logs_panels) == 1
        expr = logs_panels[0]["targets"][0]["expr"]
        for needle in ('app=~"$app"', 'area=~"$area"', 'container=~"$container"'):
            assert needle in expr, f"game-overview.json Loki 日志查询未接入 {needle}: {expr}"
    elif path.name == "overview.json":
        vars_by_name = {v["name"]: v for v in data.get("templating", {}).get("list", [])}
        for req_var in ("app", "area", "container"):
            assert req_var in vars_by_name, f"overview.json 缺少 ${req_var} 模板变量"
    elif path.name == "skynet-node.json":
        vars_by_name = {v["name"]: v for v in data.get("templating", {}).get("list", [])}
        for req_var in ("app", "area", "instance"):
            assert req_var in vars_by_name, f"skynet-node.json 缺少 ${req_var} 模板变量"
    checked += 1

assert checked == 4, f"期望 4 份监控看板，实际={checked}"
print(f"Grafana 看板 JSON 校验通过（共 {checked} 份）")
PY

# 7. 经 run.sh 渲染全部监控清单（默认目录 + 外部 --project-dir），断言全部程序侧挂载源落在 INFRA_ROOT/monitoring 下
TMP_STATE=$(CDPATH= cd -P "$(mktemp -d)" && pwd)
trap 'rm -rf "$TMP_STATE"' EXIT INT TERM
mkdir -p "$TMP_STATE/envs"
cp "$mon_dir/alertmanager/alertmanager.yml" "$TMP_STATE/prod-alertmanager.yml"

cat > "$TMP_STATE/envs/monitor.local.env" <<'EOF'
CENTER_BIND_HOST=127.0.0.1
GRAFANA_ADMIN_PASSWORD=check-dummy-password
ALLOY_HOST_INSTANCE=check-dev-host
EOF

cat > "$TMP_STATE/envs/prod-monitor-center.local.env" <<EOF
CENTER_BIND_HOST=10.0.0.10
GRAFANA_ADMIN_PASSWORD=check-dummy-password
ALERTMANAGER_CONFIG_FILE=$TMP_STATE/prod-alertmanager.yml
EOF

cat > "$TMP_STATE/envs/prod-monitor-agent.local.env" <<'EOF'
PROMETHEUS_REMOTE_WRITE_URL=http://10.0.0.10:9090/api/v1/write
LOKI_PUSH_URL=http://10.0.0.10:3100/loki/api/v1/push
ALLOY_HOST_INSTANCE=check-prod-host
EOF

verify_rendered_monitoring() {
    label=$1
    expect_external_am=$2
    rendered_json=$3
    printf '%s\n' "$rendered_json" | python3 -c '
import json
from pathlib import Path
import sys

label = sys.argv[1]
infra_root = Path(sys.argv[2]).resolve()
mon_root = (infra_root / "monitoring").resolve()
ext_am = Path(sys.argv[3]).resolve()
expect_ext_am = sys.argv[4] == "1"

cfg = json.load(sys.stdin)
expected_program_mounts = {
    ("prometheus", "/etc/prometheus/prometheus.yml"): mon_root / "prometheus" / "prometheus.yml",
    ("prometheus", "/etc/prometheus/rules"): mon_root / "prometheus" / "rules",
    ("loki", "/etc/loki/loki.yml"): mon_root / "loki" / "loki.yml",
    ("grafana", "/etc/grafana/provisioning"): mon_root / "grafana" / "provisioning",
    ("grafana", "/var/lib/grafana/dashboards"): mon_root / "grafana" / "dashboards",
    ("alloy", "/etc/alloy/config.alloy"): mon_root / "alloy" / "config.alloy",
}
expected_am_source = ext_am if expect_ext_am else (mon_root / "alertmanager" / "alertmanager.yml")

errors = []
for svc_name, svc in (cfg.get("services") or {}).items():
    labels = svc.get("labels") or {}
    mport = labels.get("skynet.metrics.port")
    if mport is not None:
        if svc.get("network_mode") == "host":
            errors.append(f"{label} {svc_name}: 禁止带 skynet.metrics.port 使用 network_mode: host")
        for p in svc.get("ports") or []:
            if isinstance(p, dict) and p.get("target") is not None and str(p["target"]) == str(mport):
                errors.append(f"{label} {svc_name}: 禁止映射 skynet.metrics.port ({mport})")

    for vol in svc.get("volumes") or []:
        if not isinstance(vol, dict) or vol.get("type") != "bind":
            continue
        tgt = vol.get("target")
        src = Path(vol.get("source", "")).resolve()
        if (svc_name, tgt) in expected_program_mounts:
            exp = expected_program_mounts[(svc_name, tgt)].resolve()
            if src != exp or not src.exists():
                errors.append(f"{label} {svc_name}:{tgt} 挂载源不匹配: expected={exp} actual={src}")
        elif (svc_name, tgt) == ("alertmanager", "/etc/alertmanager/alertmanager.yml"):
            if src != expected_am_source or not src.is_file():
                errors.append(f"{label} alertmanager 配置挂载源不匹配: expected={expected_am_source} actual={src}")

if errors:
    for err in errors:
        print(err, file=sys.stderr)
    sys.exit(1)
' "$label" "$infra_root" "$TMP_STATE/prod-alertmanager.yml" "$expect_external_am"
}

# 7a. 默认目录经 run.sh 渲染（仅靠环境变量，不污染仓内 *.local.env）
default_mon_json=$(
    GRAFANA_ADMIN_PASSWORD=check-dummy-password \
    ALLOY_HOST_INSTANCE=check-default-host \
        sh "$run_sh" monitor config --format json
)
verify_rendered_monitoring "default-dir/monitor" 0 "$default_mon_json"

# 7b. 外部 --project-dir 经 run.sh 渲染全部三套监控清单
ext_mon_json=$(sh "$run_sh" --project-dir "$TMP_STATE" monitor config --format json)
verify_rendered_monitoring "external-dir/monitor" 0 "$ext_mon_json"

ext_center_json=$(sh "$run_sh" --project-dir "$TMP_STATE" prod-monitor-center config --format json)
verify_rendered_monitoring "external-dir/prod-monitor-center" 1 "$ext_center_json"

ext_agent_json=$(sh "$run_sh" --project-dir "$TMP_STATE" prod-monitor-agent config --format json)
verify_rendered_monitoring "external-dir/prod-monitor-agent" 0 "$ext_agent_json"

printf '%s\n' '监控配置、告警规则单测、Alloy/Loki/Alertmanager、看板与 run.sh 挂载归属校验全部通过'
