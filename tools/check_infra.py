#!/usr/bin/env python3
"""Validate all 6 skynet_infra manifests (ports, labels, INFRA_ROOT mounts) and repository hygiene."""

from __future__ import annotations

import ipaddress
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

INFRA_ROOT = Path(__file__).resolve().parents[1]
RUN_SH = INFRA_ROOT / "run.sh"

EXPECTED_MANIFESTS = {
    "data",
    "ingress",
    "monitor",
    "prod-apisix",
    "prod-monitor-center",
    "prod-monitor-agent",
}

LINK_RE = re.compile(r"\[[^\]]+\]\(([^)]+)\)")


def is_private_or_loopback_ipv4(raw: str) -> bool:
    if not raw:
        return False
    try:
        ip = ipaddress.IPv4Address(raw)
    except ValueError:
        return False
    return ip.is_loopback or ip.is_private


def render_env(project_dir: Path, env_name: str) -> dict:
    proc = subprocess.run(
        ["sh", str(RUN_SH), "--project-dir", str(project_dir), env_name, "config", "--format", "json"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"run.sh --project-dir {project_dir} {env_name} config 失败:\n{proc.stderr}"
        )
    return json.loads(proc.stdout)


def check_manifests(errors: list[str]) -> None:
    actual = {
        p.stem
        for p in (INFRA_ROOT / "envs").glob("*.env")
        if not p.name.endswith(".local.env")
    }
    if actual != EXPECTED_MANIFESTS:
        errors.append(
            f"envs/*.env 清单集合不符: expected={sorted(EXPECTED_MANIFESTS)} actual={sorted(actual)}"
        )

    with tempfile.TemporaryDirectory() as tmp:
        state_dir = Path(tmp).resolve()
        (state_dir / "envs").mkdir(parents=True)
        (state_dir / "secrets" / "dev").mkdir(parents=True)
        (state_dir / "secrets" / "dev" / "mongo.password").write_text("check-mongo\n", encoding="utf-8")
        (state_dir / "secrets" / "dev" / "redis.password").write_text("check-redis\n", encoding="utf-8")
        ext_live = state_dir / "ingress-home" / "live"
        ext_live.mkdir(parents=True)
        ext_am = state_dir / "prod-alertmanager.yml"
        ext_am.write_text(
            (INFRA_ROOT / "monitoring" / "alertmanager" / "alertmanager.yml").read_text(encoding="utf-8"),
            encoding="utf-8",
        )

        (state_dir / "envs" / "data.local.env").write_text(
            "DATA_BIND_HOST=127.0.0.1\nSECRETS_DIR=./secrets/dev\n", encoding="utf-8"
        )
        (state_dir / "envs" / "ingress.local.env").write_text(
            f"APISIX_NODE_NAME=apisix-dev\nAPISIX_PROXY_BIND_HOST=127.0.0.1\nINGRESS_HOME={state_dir / 'ingress-home'}\n",
            encoding="utf-8",
        )
        (state_dir / "envs" / "monitor.local.env").write_text(
            "CENTER_BIND_HOST=127.0.0.1\nGRAFANA_ADMIN_PASSWORD=check-pw\nALLOY_HOST_INSTANCE=dev-host\n",
            encoding="utf-8",
        )
        (state_dir / "envs" / "prod-apisix-1.local.env").write_text(
            f"APISIX_NODE_NAME=apisix_1\nAPISIX_PROXY_BIND_HOST=10.0.0.11\nINGRESS_LIVE_DIR={ext_live}\n",
            encoding="utf-8",
        )
        (state_dir / "envs" / "prod-monitor-center.local.env").write_text(
            f"CENTER_BIND_HOST=10.0.0.10\nGRAFANA_ADMIN_PASSWORD=check-pw\nALERTMANAGER_CONFIG_FILE={ext_am}\n",
            encoding="utf-8",
        )
        (state_dir / "envs" / "prod-monitor-agent.local.env").write_text(
            "PROMETHEUS_REMOTE_WRITE_URL=http://10.0.0.10:9090/api/v1/write\n"
            "LOKI_PUSH_URL=http://10.0.0.10:3100/loki/api/v1/push\n"
            "ALLOY_HOST_INSTANCE=prod-host-1\n",
            encoding="utf-8",
        )

        cases = [
            ("data", "skynet-infra-dev-data", {"mongo", "redis"}),
            ("ingress", "skynet-infra-dev-ingress", {"apisix"}),
            ("monitor", "skynet-infra-dev-monitor", {"prometheus", "alertmanager", "loki", "grafana", "alloy"}),
            ("prod-apisix-1", "skynet-infra-ingress-apisix_1", {"apisix"}),
            ("prod-monitor-center", "skynet-infra-monitor-center", {"prometheus", "alertmanager", "loki", "grafana"}),
            ("prod-monitor-agent", "skynet-infra-monitor-agent", {"alloy"}),
        ]

        program_mount_prefixes = {
            ("apisix", "/usr/local/apisix/conf/config.yaml"): INFRA_ROOT / "ingress" / "config.yaml",
            ("apisix", "/opt/apisix-entrypoint.sh"): INFRA_ROOT / "ingress" / "entrypoint.sh",
            ("prometheus", "/etc/prometheus/prometheus.yml"): INFRA_ROOT / "monitoring" / "prometheus" / "prometheus.yml",
            ("prometheus", "/etc/prometheus/rules"): INFRA_ROOT / "monitoring" / "prometheus" / "rules",
            ("loki", "/etc/loki/loki.yml"): INFRA_ROOT / "monitoring" / "loki" / "loki.yml",
            ("grafana", "/etc/grafana/provisioning"): INFRA_ROOT / "monitoring" / "grafana" / "provisioning",
            ("grafana", "/var/lib/grafana/dashboards"): INFRA_ROOT / "monitoring" / "grafana" / "dashboards",
            ("alloy", "/etc/alloy/config.alloy"): INFRA_ROOT / "monitoring" / "alloy" / "config.alloy",
        }

        for env_name, expected_proj, expected_svcs in cases:
            cfg = render_env(state_dir, env_name)
            if cfg.get("name") != expected_proj:
                errors.append(f"{env_name}: 项目名不符 expected={expected_proj} actual={cfg.get('name')}")
            svcs = cfg.get("services") or {}
            if set(svcs.keys()) != expected_svcs:
                errors.append(f"{env_name}: 服务集合不符 expected={sorted(expected_svcs)} actual={sorted(svcs.keys())}")

            for svc_name, svc in svcs.items():
                labels = svc.get("labels") or {}
                mport = labels.get("skynet.metrics.port")
                if svc_name == "apisix":
                    if str(mport) != "9091":
                        errors.append(f"{env_name} apisix: skynet.metrics.port 须为 9091，当前={mport!r}")
                    if labels.get("skynet.metrics.path") != "/apisix/prometheus/metrics":
                        errors.append(f"{env_name} apisix: skynet.metrics.path 非法")
                    if not str(labels.get("skynet.node", "")).strip():
                        errors.append(f"{env_name} apisix: 缺少 skynet.node 标签")

                if mport is not None:
                    if svc.get("network_mode") == "host":
                        errors.append(f"{env_name} {svc_name}: 带 skynet.metrics.port 禁止 network_mode: host")
                    for p in svc.get("ports") or []:
                        if isinstance(p, dict) and str(p.get("target")) == str(mport):
                            errors.append(f"{env_name} {svc_name}: 禁止映射 skynet.metrics.port ({mport})")

                for p in svc.get("ports") or []:
                    if not isinstance(p, dict):
                        continue
                    tgt = int(p.get("target", 0))
                    hip = str(p.get("host_ip", ""))
                    if not is_private_or_loopback_ipv4(hip):
                        errors.append(f"{env_name} {svc_name}:{tgt} 绑定地址须为私网/回环 IPv4，当前={hip!r}")
                    if svc_name == "apisix" and tgt in (9080, 9090, 9091, 9092, 9180):
                        errors.append(f"{env_name} apisix: 禁止映射端口 {tgt}")

                for vol in svc.get("volumes") or []:
                    if not isinstance(vol, dict) or vol.get("type") != "bind":
                        continue
                    tgt = vol.get("target")
                    src = Path(vol.get("source", "")).resolve()
                    if (svc_name, tgt) in program_mount_prefixes:
                        exp = program_mount_prefixes[(svc_name, tgt)].resolve()
                        if src != exp or not src.exists():
                            errors.append(
                                f"{env_name} {svc_name}:{tgt} 挂载源必须落在 INFRA_ROOT 下: expected={exp} actual={src}"
                            )
                    elif (svc_name, tgt) == ("alertmanager", "/etc/alertmanager/alertmanager.yml"):
                        if env_name == "prod-monitor-center":
                            if src != ext_am.resolve():
                                errors.append(f"{env_name} alertmanager 必须挂载外部配置: {src}")
                        else:
                            exp_dev = (INFRA_ROOT / "monitoring" / "alertmanager" / "alertmanager.yml").resolve()
                            if src != exp_dev:
                                errors.append(f"{env_name} alertmanager 默认配置须落在 INFRA_ROOT: {src}")


def check_docs_and_hygiene(errors: list[str]) -> None:
    if (INFRA_ROOT / ".gitmodules").exists():
        errors.append("skynet_infra 必须零子模块，禁止存在 .gitmodules")
    if (INFRA_ROOT / "project.env").exists():
        errors.append("skynet_infra 不使用 project.env，应移除")

    md_files = [
        INFRA_ROOT / "README.md",
        INFRA_ROOT / "AGENTS.md",
        INFRA_ROOT / "CHANGELOG.md",
        *sorted((INFRA_ROOT / "docs").glob("*.md")),
    ]
    for md in md_files:
        if not md.is_file():
            errors.append(f"缺少文档: {md.relative_to(INFRA_ROOT)}")
            continue
        raw = md.read_bytes()
        if b"\r\n" in raw:
            errors.append(f"{md.relative_to(INFRA_ROOT)}: 换行符必须为 LF")
        if not raw.endswith(b"\n") or raw.endswith(b"\n\n"):
            errors.append(f"{md.relative_to(INFRA_ROOT)}: 文件末尾必须有且仅有一个换行符")
        text = raw.decode("utf-8")
        in_code = False
        cleaned_lines = []
        for line in text.splitlines():
            if line.strip().startswith("```"):
                in_code = not in_code
                continue
            if not in_code:
                cleaned_lines.append(line)
        for target in LINK_RE.findall("\n".join(cleaned_lines)):
            if target.startswith(("http://", "https://", "mailto:", "#")):
                continue
            path_part, _, _ = target.partition("#")
            dest = (md.parent / path_part).resolve()
            try:
                dest.relative_to(INFRA_ROOT)
            except ValueError:
                errors.append(f"{md.relative_to(INFRA_ROOT)}: 禁止仓外相对链接 ({target})")
                continue
            if not dest.exists():
                errors.append(f"{md.relative_to(INFRA_ROOT)}: 悬空链接 ({target})")


def main() -> int:
    errors: list[str] = []
    check_manifests(errors)
    check_docs_and_hygiene(errors)
    if errors:
        print(f"skynet_infra 校验失败（共 {len(errors)} 项）：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    print("skynet_infra 静态门禁通过：6 份清单端口红线、skynet.metrics.* 标签、INFRA_ROOT 挂载归属与文档链接全部通过。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
