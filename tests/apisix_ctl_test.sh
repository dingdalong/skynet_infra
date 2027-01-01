#!/bin/sh
# APISIX 公共维护工具 ingress/apisix-ctl.sh 纯离线自动化验收（零 Docker / 零外网依赖）：
# - 验证显式 INGRESS_HOME、仓外路径守卫（拒绝写入程序仓内）、render --init / 仅残留锁重试 / 重复 init 拦截、严格读取 routes.json；
# - 验证 gate-add / gate-move / gate-remove 幂等、并发、跨区地址冲突、APP_NAME/节点名/私网 IPv4（含 100.64/10）校验、防旧地址误删、末节点移除；
# - 验证 /_ingress/rev 绑定 realip_remote_addr==127.0.0.1、熔断自动回滚、未收敛拦截与只读程序目录隔离。
set -eu

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
INFRA_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CTL_SH="$INFRA_ROOT/ingress/apisix-ctl.sh"

exec python3 -B - "$CTL_SH" "$INFRA_ROOT" <<'PY'
from __future__ import annotations

import fcntl
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

CTL_SH = Path(sys.argv[1]).resolve()
INFRA_ROOT = Path(sys.argv[2]).resolve()


def run_ctl(env: dict[str, str], *args: str, expect_ok: bool = True, ctl_sh: Path = CTL_SH) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        ["sh", str(ctl_sh), *args],
        env=env,
        text=True,
        capture_output=True,
        check=False,
    )
    if expect_ok and proc.returncode != 0:
        raise AssertionError(
            f"期望成功但失败 args={args} rc={proc.returncode}\nstdout:\n{proc.stdout}\nstderr:\n{proc.stderr}"
        )
    if not expect_ok and proc.returncode == 0:
        raise AssertionError(f"期望失败但成功 args={args}\nstdout:\n{proc.stdout}\nstderr:\n{proc.stderr}")
    return proc


def file_mode(path: Path) -> int:
    return stat.S_IMODE(path.stat().st_mode)


def write_docker_shim(bin_dir: Path, container_map: dict[str, dict[str, str]]) -> None:
    map_file = bin_dir / "container_map.json"
    map_file.write_text(json.dumps(container_map), encoding="utf-8")
    shim = bin_dir / "docker"
    shim.write_text(
        f"""#!/usr/bin/env python3
import json, re, sys
from pathlib import Path

cmap = json.loads(Path({str(map_file)!r}).read_text(encoding="utf-8"))
if len(sys.argv) < 5 or sys.argv[1] != "exec":
    sys.stderr.write("unexpected docker args: " + str(sys.argv) + "\\n")
    sys.exit(1)
cname = sys.argv[2]
script = sys.argv[-1]
info = cmap.get(cname)
if not info:
    sys.stderr.write("unknown container: " + cname + "\\n")
    sys.exit(1)

fault_path = Path(info["fault_file"])
faults = json.loads(fault_path.read_text(encoding="utf-8")) if fault_path.is_file() else {{}}
if faults.get("exec_fail"):
    sys.stderr.write("simulated docker exec failure\\n")
    sys.exit(1)

live_json = Path(info["live_dir"]) / "apisix.json"
if not live_json.is_file():
    sys.stderr.write("missing live apisix.json\\n")
    sys.exit(1)
doc = json.loads(live_json.read_text(encoding="utf-8"))

m_port = re.search(r"/dev/tcp/127\\.0\\.0\\.1/(\\d+)", script)
m_path = re.search(r"GET ([^ ]+) HTTP/1\\.0", script)
port = int(m_port.group(1))
path = m_path.group(1)

if port == 9080 and path == "/_ingress/rev":
    body = "{{}}"
    for r in doc.get("routes") or []:
        if r.get("id") == "_ingress_meta":
            body = r["plugins"]["mocking"]["response_example"]
    sys.stdout.write("HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\n\\r\\n" + body)
    sys.exit(0)

if port == 9090 and path == "/v1/routes":
    routes = list(doc.get("routes") or [])
    drop_rid = faults.get("drop_route_id")
    if drop_rid:
        routes = [r for r in routes if r.get("id") != drop_rid]
    out = [{{"value": r}} for r in routes]
    sys.stdout.write("HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\n\\r\\n" + json.dumps(out))
    sys.exit(0)

if port == 9090 and path == "/v1/upstreams":
    ups = list(doc.get("upstreams") or [])
    drop_uid = faults.get("drop_upstream_id")
    if drop_uid:
        ups = [u for u in ups if u.get("id") != drop_uid]
    out = []
    for u in ups:
        nodes_list = []
        for k, w in (u.get("nodes") or {{}}).items():
            h, p = k.rsplit(":", 1)
            nodes_list.append({{"host": h, "port": int(p), "weight": int(w)}})
        u_copy = dict(u)
        u_copy["nodes"] = nodes_list
        out.append({{"value": u_copy}})
    sys.stdout.write("HTTP/1.1 200 OK\\r\\nContent-Type: application/json\\r\\n\\r\\n" + json.dumps(out))
    sys.exit(0)

sys.stderr.write(f"unsupported probe {{port}} {{path}}\\n")
sys.exit(1)
""",
        encoding="utf-8",
    )
    os.chmod(shim, 0o755)


def main() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        home = root / "ingress_home"
        bin_dir = root / "bin"
        live1 = root / "host1_live"
        live2 = root / "host2_live"
        fault1 = root / "fault1.json"
        fault2 = root / "fault2.json"
        for d in (bin_dir, live1, live2):
            d.mkdir(parents=True)

        write_docker_shim(
            bin_dir,
            {
                "apisix-c1": {"live_dir": str(live1), "fault_file": str(fault1)},
                "apisix-c2": {"live_dir": str(live2), "fault_file": str(fault2)},
            },
        )
        env = dict(os.environ)
        env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
        env["INGRESS_HOME"] = str(home)
        env["INGRESS_PROBE_TIMEOUT_SEC"] = "1.5"
        env["INGRESS_POST_REV_SETTLE_SEC"] = "0.1"

        # 1. 禁止未设置 INGRESS_HOME 回落 .local；拒绝仓内路径与相对路径
        no_home_env = dict(env)
        no_home_env.pop("INGRESS_HOME", None)
        res_no_home = run_ctl(no_home_env, "render", "--init", expect_ok=False)
        assert "INGRESS_HOME" in res_no_home.stderr
        assert not (CTL_SH.parent / ".local").exists()

        in_repo_home = INFRA_ROOT / "ingress" / "leaked_home"
        res_in_repo = run_ctl(dict(env, INGRESS_HOME=str(in_repo_home)), "render", "--init", expect_ok=False)
        assert "禁止指向程序仓库目录内" in res_in_repo.stderr
        assert not in_repo_home.exists()

        res_rel = run_ctl(dict(env, INGRESS_HOME="relative_ingress_home"), "render", "--init", expect_ok=False)
        assert "绝对路径" in res_rel.stderr

        run_ctl(env, "render", expect_ok=False)
        run_ctl(env, "status", expect_ok=False)
        run_ctl(env, "gate-add", "demo", "1", "gate", "10.0.1.11:19101", expect_ok=False)

        # 2. 仅残留 state/.ctl.lock 允许 render --init 重试；完成后禁止重复 --init
        (home / "state").mkdir(parents=True, exist_ok=True)
        stale_lock = home / "state" / ".ctl.lock"
        stale_lock.write_text("pid=99999 ts=100\n", encoding="utf-8")
        os.utime(stale_lock, (100, 100))

        run_ctl(env, "render", "--init")
        routes_doc = json.loads((home / "state" / "routes.json").read_text(encoding="utf-8"))
        assert routes_doc == {"version": 2, "areas": {}}
        init_live = home / "live" / "apisix.json"
        init_doc = json.loads(init_live.read_text(encoding="utf-8"))
        assert len(init_doc["routes"]) == 1
        meta_r = init_doc["routes"][0]
        assert meta_r["id"] == "_ingress_meta"
        assert meta_r["vars"] == [["realip_remote_addr", "==", "127.0.0.1"]]
        assert "ssls" not in init_doc
        assert file_mode(init_live) == 0o644
        assert not (home / "live" / "ssl_metrics.prom").exists()

        in_repo_out = INFRA_ROOT / "ingress" / "leaked_live"
        res_out_repo = run_ctl(env, "render", "--out-dir", str(in_repo_out), expect_ok=False)
        assert "禁止指向程序仓库目录内" in res_out_repo.stderr
        assert not in_repo_out.exists()

        (home / "state" / "hosts.list").write_text(
            f"local name=bad-in-repo live={in_repo_out} container=apisix-c1\n",
            encoding="utf-8",
        )
        res_host_repo = run_ctl(env, "apply", expect_ok=False)
        assert "禁止指向程序仓库目录内" in res_host_repo.stderr
        assert not in_repo_out.exists()
        (home / "state" / "hosts.list").unlink()

        run_ctl(env, "render", "--init", expect_ok=False)
        run_ctl(env, "render")
        st_no_hosts = run_ctl(env, "status", expect_ok=False)
        assert "hosts.list" in st_no_hosts.stderr

        # 3. 输入校验：APP_NAME、area_id、Gate 节点名、上游私网 IPv4（含 100.64/10 放行）
        for bad_args in (
            ("gate-add", "acme-rpg", "1", "gate", "10.0.1.11:19101"),
            ("gate-add", "BAD_GAME", "1", "gate", "10.0.1.11:19101"),
            ("gate-add", "1game", "1", "gate", "10.0.1.11:19101"),
            ("gate-add", "demo", "0", "gate", "10.0.1.11:19101"),
            ("gate-add", "demo", "01", "gate", "10.0.1.11:19101"),
            ("gate-add", "demo", "1", "game", "10.0.1.11:19101"),
            ("gate-add", "demo", "1", "game_1", "10.0.1.11:19101"),
            ("gate-add", "demo", "1", "center", "10.0.1.11:19101"),
            ("gate-add", "demo", "1", "__gate", "10.0.1.11:19101"),
            ("gate-add", "demo", "1", "gate|1", "10.0.1.11:19101"),
            ("gate-add", "demo", "1", "gate", "127.0.0.1:19101"),
            ("gate-add", "demo", "1", "gate", "0.0.0.0:19101"),
            ("gate-add", "demo", "1", "gate", "8.8.8.8:19101"),
            ("gate-add", "demo", "1", "gate", "100.63.0.1:19101"),
            ("gate-add", "demo", "1", "gate", "100.128.0.1:19101"),
            ("gate-add", "demo", "1", "gate", "172.32.0.1:19101"),
            ("gate-add", "demo", "1", "gate", "010.0.0.1:19101"),
            ("gate-add", "demo", "1", "gate", "gate1.internal:19101"),
            ("gate-add", "demo", "1", "gate", "[::1]:19101"),
            ("gate-add", "demo", "1", "gate", "10.0.1.11:0"),
        ):
            bad_input = run_ctl(env, *bad_args, expect_ok=False)
            assert "hosts.list" not in bad_input.stderr, bad_args
        no_hosts = run_ctl(env, "gate-add", "demo", "1", "gate", "10.0.1.11:19101", expect_ok=False)
        assert "hosts.list" in no_hosts.stderr
        assert json.loads((home / "state" / "routes.json").read_text(encoding="utf-8")) == {"version": 2, "areas": {}}

        # 4. 双接入机 apply + gate-add（含 100.64/10 云内网段）/ gate-move / gate-remove
        (home / "state" / "hosts.list").write_text(
            f"local name=apisix-1 live={live1} container=apisix-c1\n"
            f"local name=apisix-2 live={live2} container=apisix-c2\n",
            encoding="utf-8",
        )
        run_ctl(env, "apply")
        run_ctl(env, "gate-add", "demo", "1", "gate", "100.64.1.11:19101")
        rendered_doc = json.loads((live1 / "apisix.json").read_text(encoding="utf-8"))
        demo_route = next(r for r in rendered_doc["routes"] if r["id"] == "game-demo-area-1")
        assert demo_route["uri"] == "/g/demo/area_1/ws"
        assert "proxy-rewrite" not in demo_route["plugins"]
        assert (live2 / "apisix.json").read_bytes() == (live1 / "apisix.json").read_bytes()
        assert file_mode(live1 / "apisix.json") == 0o644
        mtime_first = int((live1 / "apisix.json").stat().st_mtime)

        run_ctl(env, "gate-add", "demo", "1", "gate", "100.64.1.11:19101")
        run_ctl(env, "gate-add", "demo", "1", "gate", "10.0.1.99:19101", expect_ok=False)
        run_ctl(env, "gate-add", "other_game", "1", "gate", "100.64.1.11:19101", expect_ok=False)

        run_ctl(env, "gate-add", "demo", "1", "gate_2", "172.16.1.12:19102")
        mtime_second = int((live1 / "apisix.json").stat().st_mtime)
        assert mtime_second >= mtime_first + 1
        assert file_mode(live1 / "apisix.json") == 0o644
        assert file_mode(live1 / "apisix.json.prev") == 0o644
        st_out = run_ctl(env, "status")
        assert "gate=100.64.1.11:19101" in st_out.stdout and "gate_2=172.16.1.12:19102" in st_out.stdout

        run_ctl(env, "gate-move", "demo", "1", "gate_missing", "100.64.1.11:19101", "192.168.1.20:19105", expect_ok=False)
        run_ctl(env, "gate-move", "demo", "1", "gate", "10.0.1.99:19101", "192.168.1.20:19105", expect_ok=False)
        run_ctl(env, "gate-move", "demo", "1", "gate", "100.64.1.11:19101", "172.16.1.12:19102", expect_ok=False)
        run_ctl(env, "gate-move", "demo", "1", "gate", "100.64.1.11:19101", "192.168.1.20:19105")
        run_ctl(env, "gate-move", "demo", "1", "gate", "100.64.1.11:19101", "192.168.1.20:19105")

        run_ctl(env, "gate-remove", "demo", "1", "gate", "100.64.1.11:19101", expect_ok=False)
        run_ctl(env, "gate-remove", "demo", "1", "gate_2", "172.16.1.12:19102")
        run_ctl(env, "gate-remove", "demo", "1", "gate_2", "172.16.1.12:19102")

        # 5. 并发文件锁与双进程并发修改保护
        lock_fd = os.open(str(home / "state" / ".ctl.lock"), os.O_CREAT | os.O_RDWR, 0o644)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            lock_fail = run_ctl(env, "apply", expect_ok=False)
            assert "正在运行" in lock_fail.stderr
        finally:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
            os.close(lock_fd)

        p_a = subprocess.Popen(
            ["sh", str(CTL_SH), "gate-add", "demo", "2", "gate_a", "10.0.2.11:19101"],
            env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        p_b = subprocess.Popen(
            ["sh", str(CTL_SH), "gate-add", "demo", "2", "gate_b", "10.0.2.12:19102"],
            env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        _out_a, err_a = p_a.communicate(timeout=15)
        _out_b, err_b = p_b.communicate(timeout=15)
        assert p_a.returncode == 0 or p_b.returncode == 0, f"双并发均失败: a={err_a} b={err_b}"
        if p_a.returncode != 0:
            assert "正在运行" in err_a
            run_ctl(env, "gate-add", "demo", "2", "gate_a", "10.0.2.11:19101")
        if p_b.returncode != 0:
            assert "正在运行" in err_b
            run_ctl(env, "gate-add", "demo", "2", "gate_b", "10.0.2.12:19102")
        run_ctl(env, "status")

        # 6. 名单缺失、损坏或非法结构均在写入和分发前失败
        saved_routes = (home / "state" / "routes.json").read_text(encoding="utf-8")
        saved_live1 = (live1 / "apisix.json").read_text(encoding="utf-8")
        saved_live2 = (live2 / "apisix.json").read_text(encoding="utf-8")

        (home / "state" / "routes.json").unlink()
        run_ctl(env, "gate-add", "demo", "3", "gate", "10.0.3.11:19101", expect_ok=False)
        run_ctl(env, "gate-move", "demo", "1", "gate", "192.168.1.20:19105", "10.0.1.50:19105", expect_ok=False)
        run_ctl(env, "gate-remove", "demo", "1", "gate", "192.168.1.20:19105", expect_ok=False)
        run_ctl(env, "apply", expect_ok=False)
        run_ctl(env, "render", expect_ok=False)
        run_ctl(env, "render", "--init", expect_ok=False)
        run_ctl(env, "status", expect_ok=False)
        assert not (home / "state" / "routes.json").exists()
        assert (live1 / "apisix.json").read_text(encoding="utf-8") == saved_live1
        assert (live2 / "apisix.json").read_text(encoding="utf-8") == saved_live2

        for bad_content in (
            "{not valid json",
            json.dumps({"version": 99, "areas": {}}),
            json.dumps({"version": 2, "areas": {"demo/area_1": {"game": "demo", "area_id": 1, "gates": {}}}}),
        ):
            (home / "state" / "routes.json").write_text(bad_content, encoding="utf-8")
            run_ctl(env, "gate-add", "demo", "3", "gate", "10.0.3.11:19101", expect_ok=False)
            run_ctl(env, "apply", expect_ok=False)
            run_ctl(env, "render", expect_ok=False)
            run_ctl(env, "status", expect_ok=False)
            assert (live1 / "apisix.json").read_text(encoding="utf-8") == saved_live1
            assert (live2 / "apisix.json").read_text(encoding="utf-8") == saved_live2

        (home / "state" / "routes.json").write_text(saved_routes, encoding="utf-8")

        # 7. 故障熔断、自动回滚、未收敛拦截与 apply 恢复
        rev_before_fault = json.loads((live1 / "apisix.json").read_text(encoding="utf-8"))["routes"][-1]["plugins"]["mocking"]["response_example"]
        fault1.write_text(json.dumps({"drop_upstream_id": "up-demo-area-3"}), encoding="utf-8")
        fail_add = run_ctl(env, "gate-add", "demo", "3", "gate", "10.0.3.11:19101", expect_ok=False)
        assert "ROLLBACK OK" in fail_add.stderr
        assert json.loads((live1 / "apisix.json").read_text(encoding="utf-8"))["routes"][-1]["plugins"]["mocking"]["response_example"] == rev_before_fault
        assert json.loads((live2 / "apisix.json").read_text(encoding="utf-8"))["routes"][-1]["plugins"]["mocking"]["response_example"] == rev_before_fault
        assert (home / "state" / "deploy.state").is_file()

        for blocked_args in (
            ("gate-add", "demo", "1", "gate", "192.168.1.20:19105"),
            ("gate-move", "demo", "1", "gate", "192.168.1.20:19105", "192.168.1.20:19105"),
            ("gate-remove", "demo", "99", "gate_none", "10.0.9.1:19101"),
            ("gate-add", "demo", "9", "gate", "10.0.9.11:19101"),
        ):
            blk = run_ctl(env, *blocked_args, expect_ok=False)
            assert "尚未全量收敛" in blk.stderr
        st_unconv = run_ctl(env, "status", expect_ok=False)
        assert "存在未收敛发布" in st_unconv.stdout

        fault1.unlink()
        run_ctl(env, "apply")
        assert not (home / "state" / "deploy.state").exists()
        run_ctl(env, "status")

        # 8. 落盘中断恢复 -> apply 按磁盘完整名单收敛
        cur_routes = json.loads((home / "state" / "routes.json").read_text(encoding="utf-8"))
        cur_routes["areas"]["demo/area_4"] = {"game": "demo", "area_id": 4, "gates": {"gate": "10.0.4.11:19101"}}
        (home / "state" / "routes.json").write_text(json.dumps(cur_routes, indent=2) + "\n", encoding="utf-8")
        (home / "state" / "deploy.state").write_text(
            json.dumps({"target_rev": "interrupted", "updated_at": 1, "hosts": {}}),
            encoding="utf-8",
        )
        run_ctl(env, "gate-add", "demo", "5", "gate", "10.0.5.11:19101", expect_ok=False)
        run_ctl(env, "apply")
        assert not (home / "state" / "deploy.state").exists()
        run_ctl(env, "status")

        # 9. 移除全部大区的最后一台 Gate -> 保留合法 version 2 空名单
        run_ctl(env, "gate-remove", "demo", "1", "gate", "192.168.1.20:19105")
        run_ctl(env, "gate-remove", "demo", "2", "gate_a", "10.0.2.11:19101")
        run_ctl(env, "gate-remove", "demo", "2", "gate_b", "10.0.2.12:19102")
        run_ctl(env, "gate-remove", "demo", "3", "gate", "10.0.3.11:19101")
        run_ctl(env, "gate-remove", "demo", "4", "gate", "10.0.4.11:19101")
        assert json.loads((home / "state" / "routes.json").read_text(encoding="utf-8")) == {"version": 2, "areas": {}}
        empty_live = json.loads((live2 / "apisix.json").read_text(encoding="utf-8"))
        assert empty_live["upstreams"] == []
        assert len(empty_live["routes"]) == 1 and empty_live["routes"][0]["id"] == "_ingress_meta"
        run_ctl(env, "render")
        run_ctl(env, "status")

        # 10. 只读程序目录 + 仓外显式 INGRESS_HOME 隔离验收
        ro_infra = root / "ro_infra"
        ro_ingress = ro_infra / "ingress"
        shutil.copytree(CTL_SH.parent, ro_ingress)
        shared_home = root / "shared_ingress_home"
        for p in sorted(ro_ingress.rglob("*"), reverse=True):
            os.chmod(p, 0o444 if p.is_file() else 0o555)
        os.chmod(ro_ingress, 0o555)
        try:
            ro_env = dict(env)
            ro_env["INGRESS_HOME"] = str(shared_home)
            run_ctl(ro_env, "render", "--init", ctl_sh=ro_ingress / "apisix-ctl.sh")
            assert (shared_home / "state" / "routes.json").is_file()
            assert (shared_home / "live" / "apisix.json").is_file()
            assert file_mode(shared_home / "live" / "apisix.json") == 0o644
            assert not (ro_ingress / ".local").exists()
        finally:
            os.chmod(ro_ingress, 0o755)
            for p in ro_ingress.rglob("*"):
                os.chmod(p, 0o644 if p.is_file() else 0o755)

        # 11. SSH 目标加固校验：拒绝 - 开头 host 注入、非法端口、SSH 总时限超时与未来 mtime 等待上限
        ssh_home = root / "ssh_home"
        ssh_live = root / "ssh_live"
        ssh_live.mkdir(parents=True, exist_ok=True)
        ssh_bin = root / "ssh_bin"
        ssh_bin.mkdir(parents=True, exist_ok=True)
        ssh_log = root / "ssh_calls.jsonl"
        ssh_mode = root / "ssh_mode.txt"
        ssh_shim = ssh_bin / "ssh"
        ssh_shim.write_text(
            f"""#!/usr/bin/env python3
import json, os, subprocess, sys, time
from pathlib import Path

args = sys.argv[1:]
with open({str(ssh_log)!r}, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(args) + "\\n")

mode = Path({str(ssh_mode)!r}).read_text(encoding="utf-8").strip() if Path({str(ssh_mode)!r}).is_file() else "run"
if mode == "hang_swap" and "mv -f" in args[-1]:
    time.sleep(5)
    sys.exit(0)
if mode == "exec_local":
    cmd = args[-1]
    proc = subprocess.run(["sh", "-c", cmd], input=sys.stdin.buffer.read(), capture_output=True, check=False)
    sys.stdout.buffer.write(proc.stdout)
    sys.stderr.buffer.write(proc.stderr)
    sys.exit(proc.returncode)
sys.exit(0)
""",
            encoding="utf-8",
        )
        os.chmod(ssh_shim, 0o755)

        ssh_env = dict(env)
        ssh_env["INGRESS_HOME"] = str(ssh_home)
        ssh_env["PATH"] = f"{ssh_bin}:{env['PATH']}"
        ssh_env["INGRESS_SSH_TIMEOUT_SEC"] = "1"
        ssh_env["INGRESS_REMOTE_MTIME_WAIT_MAX_SEC"] = "1"
        run_ctl(ssh_env, "render", "--init")

        # 11a. 拒绝以 '-' 开头的 SSH host 注入与非法端口
        for bad_line in (
            f"ssh name=bad1 host=-oProxyCommand=evil live={ssh_live} container=c1\n",
            f"ssh name=bad2 host=ops@10.0.0.9 port=0 live={ssh_live} container=c1\n",
            f"ssh name=bad3 host=ops@10.0.0.9 port=65536 live={ssh_live} container=c1\n",
            f"ssh name=bad4 host=ops@10.0.0.9 port=abc live={ssh_live} container=c1\n",
        ):
            (ssh_home / "state" / "hosts.list").write_text(bad_line, encoding="utf-8")
            run_ctl(ssh_env, "apply", expect_ok=False)

        # 11b. 合法 SSH 配置在远端原子替换挂起时：必须在 INGRESS_SSH_TIMEOUT_SEC 内超时、保留 deploy.state 且不叠发回滚
        (ssh_home / "state" / "hosts.list").write_text(
            f"ssh name=edge_ssh host=ops@10.0.0.9 port=2222 live={ssh_live} container=c1\n",
            encoding="utf-8",
        )
        ssh_mode.write_text("hang_swap", encoding="utf-8")
        res_to = run_ctl(ssh_env, "apply", expect_ok=False)
        assert "超时" in res_to.stderr and "远端执行结果未知" in res_to.stderr, res_to.stderr
        assert (ssh_home / "state" / "deploy.state").is_file()
        ds = json.loads((ssh_home / "state" / "deploy.state").read_text(encoding="utf-8"))
        assert ds["hosts"]["edge_ssh"]["status"] == "failed_unknown"
        logged_calls = [json.loads(line) for line in ssh_log.read_text(encoding="utf-8").splitlines() if line.strip()]
        assert len(logged_calls) == 3  # get_prev, write_tmp, swap(timeout); 绝无第 4 次重叠回滚调用
        for call_args in logged_calls:
            assert "ServerAliveInterval=5" in call_args
            assert "ServerAliveCountMax=3" in call_args
            assert "--" in call_args and call_args[call_args.index("--") + 1] == "ops@10.0.0.9"

        # 11c. 远端文件 mtime 处于未来（时钟漂移）时，有界等待上限必须快速失败而非无限阻塞
        future_target = ssh_live / "apisix.json"
        future_target.write_text('{"routes":[],"upstreams":[]}\n', encoding="utf-8")
        future_ts = int(os.stat(future_target).st_mtime) + 60
        os.utime(future_target, (future_ts, future_ts))
        ssh_mode.write_text("exec_local", encoding="utf-8")
        ssh_env["INGRESS_SSH_TIMEOUT_SEC"] = "10"
        res_mtime = run_ctl(ssh_env, "apply", expect_ok=False)
        assert "remote mtime wait exceeded 1s" in res_mtime.stderr, res_mtime.stderr

        print("apisix-ctl.sh 离线单测全部通过（11 组核心场景，含 SSH 超时/防注入/未来 mtime 守卫）")


if __name__ == "__main__":
    main()
PY
