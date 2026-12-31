#!/bin/sh
# APISIX 公共维护工具 ingress/apisix-ctl.sh 纯离线自动化验收（零 Docker / 零外网依赖）：
# - 验证显式 INGRESS_HOME、仓外路径守卫（拒绝写入程序仓内）、render --init / 仅残留锁重试 / 重复 init 拦截、严格读取 routes.json；
# - 验证 gate-add / gate-move / gate-remove 幂等、并发、跨区地址冲突、APP_NAME/节点名/私网 IPv4 校验、防旧地址误删、末节点移除与重启；
# - 验证证书校验与热更、私钥 0600/0640 权限（含 .prev 备份与回滚，无 0644 兜底）、候选失败、落盘中断恢复、熔断回滚与只读程序目录隔离。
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
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
import threading
import time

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


def gen_ca(work: Path) -> tuple[Path, Path]:
    ca_key = work / "ca.key"
    ca_crt = work / "ca.crt"
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(ca_key), "-out", str(ca_crt),
            "-days", "365", "-subj", "/CN=IngressTestCA",
        ],
        check=True,
        capture_output=True,
    )
    return ca_crt, ca_key


def gen_leaf_cert(
    work: Path,
    ca_crt: Path,
    ca_key: Path,
    name: str,
    *,
    key_type: str = "rsa",
    san: str | None = "DNS:game.test",
    cn: str = "game.test",
    not_before_offset_days: int = -1,
    not_after_offset_days: int = 30,
) -> tuple[Path, Path]:
    key_path = work / f"{name}.key"
    csr_path = work / f"{name}.csr"
    crt_path = work / f"{name}.crt"
    ext_path = work / f"{name}.ext"

    if key_type == "rsa":
        subprocess.run(["openssl", "genrsa", "-out", str(key_path), "2048"], check=True, capture_output=True)
    else:
        subprocess.run(
            ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(key_path)],
            check=True,
            capture_output=True,
        )

    subprocess.run(
        ["openssl", "req", "-new", "-key", str(key_path), "-out", str(csr_path), "-subj", f"/CN={cn}"],
        check=True,
        capture_output=True,
    )

    ext_lines = ["basicConstraints=CA:FALSE", "keyUsage=digitalSignature,keyEncipherment", "extendedKeyUsage=serverAuth"]
    if san is not None:
        ext_lines.append(f"subjectAltName={san}")
    ext_path.write_text("\n".join(ext_lines) + "\n", encoding="utf-8")

    ca_dir = work / f"ca_db_{name}"
    ca_dir.mkdir(exist_ok=True)
    (ca_dir / "index.txt").write_text("", encoding="utf-8")
    (ca_dir / "serial").write_text("1001\n", encoding="utf-8")
    ca_cfg = ca_dir / "ca.cnf"
    ca_cfg.write_text(
        f"""[ca]
default_ca = CA_default
[CA_default]
dir = {ca_dir}
database = $dir/index.txt
new_certs_dir = $dir
certificate = {ca_crt}
private_key = {ca_key}
serial = $dir/serial
default_md = sha256
policy = policy_any
copy_extensions = none
[policy_any]
commonName = supplied
""",
        encoding="utf-8",
    )

    now = time.time()
    start_s = time.strftime("%Y%m%d%H%M%SZ", time.gmtime(now + not_before_offset_days * 86400))
    end_s = time.strftime("%Y%m%d%H%M%SZ", time.gmtime(now + not_after_offset_days * 86400))
    subprocess.run(
        [
            "openssl", "ca", "-batch", "-config", str(ca_cfg),
            "-startdate", start_s, "-enddate", end_s,
            "-extfile", str(ext_path),
            "-in", str(csr_path), "-out", str(crt_path),
        ],
        check=True,
        capture_output=True,
    )
    return crt_path, key_path


class DynamicTlsServer:
    """读取对应接入机 live/apisix.json 实时提供 TLS 握手（支持 SNI 与故障注入返回旧/错证书）。"""

    def __init__(self, live_dir: Path, fault_file: Path):
        self.live_dir = live_dir
        self.fault_file = fault_file
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.sock.listen(16)
        self.sock.settimeout(0.2)
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _pick_ssl(self, server_name: str) -> tuple[str, str] | None:
        faults = {}
        if self.fault_file.is_file():
            faults = json.loads(self.fault_file.read_text(encoding="utf-8"))
        if faults.get("drop_tls"):
            return None
        override_cert = faults.get("override_cert")
        override_key = faults.get("override_key")
        override_sni = faults.get("override_sni")
        if override_cert and override_key and (not override_sni or (server_name or "").lower() == override_sni.lower()):
            return Path(override_cert).read_text(encoding="utf-8"), Path(override_key).read_text(encoding="utf-8")

        live_json = self.live_dir / "apisix.json"
        if not live_json.is_file():
            return None
        doc = json.loads(live_json.read_text(encoding="utf-8"))
        for s in doc.get("ssls") or []:
            for pat in s.get("snis") or []:
                p = pat.lower()
                sn = (server_name or "").lower()
                if p == sn or (p.startswith("*.") and sn.endswith(p[1:]) and "." not in sn[: -len(p[1:])]):
                    return s["cert"], s["key"]
        return None

    def _make_ctx(self, cert_pem: str, key_pem: str) -> ssl.SSLContext:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        with tempfile.TemporaryDirectory() as td:
            cp = Path(td) / "c.pem"
            kp = Path(td) / "k.pem"
            cp.write_text(cert_pem, encoding="utf-8")
            kp.write_text(key_pem, encoding="utf-8")
            ctx.load_cert_chain(str(cp), str(kp))
        return ctx

    def _handle(self, conn: socket.socket) -> None:
        try:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)

            def sni_cb(ssl_sock: ssl.SSLSocket, sni_name: str, _orig_ctx: ssl.SSLContext):
                pair = self._pick_ssl(sni_name)
                if pair is None:
                    return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME
                ssl_sock.context = self._make_ctx(pair[0], pair[1])
                return None

            ctx.sni_callback = sni_cb
            live_json = self.live_dir / "apisix.json"
            if live_json.is_file():
                doc = json.loads(live_json.read_text(encoding="utf-8"))
                ssls = doc.get("ssls") or []
                if ssls:
                    ctx = self._make_ctx(ssls[0]["cert"], ssls[0]["key"])
                    ctx.sni_callback = sni_cb
            with ctx.wrap_socket(conn, server_side=True) as tls_conn:
                tls_conn.settimeout(0.5)
                try:
                    tls_conn.recv(64)
                except Exception:
                    pass
        except Exception:
            pass
        finally:
            try:
                conn.close()
            except Exception:
                pass

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def close(self) -> None:
        self._stop.set()
        try:
            self.sock.close()
        except Exception:
            pass
        self._thread.join(timeout=2)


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
        work = root / "certs_work"
        bin_dir = root / "bin"
        live1 = root / "host1_live"
        live2 = root / "host2_live"
        fault1 = root / "fault1.json"
        fault2 = root / "fault2.json"
        for d in (work, bin_dir, live1, live2):
            d.mkdir(parents=True)

        ca_crt, ca_key = gen_ca(work)
        rsa_crt, rsa_key = gen_leaf_cert(work, ca_crt, ca_key, "rsa_ok", key_type="rsa", san="DNS:game.test", cn="game.test")
        ec_crt, ec_key = gen_leaf_cert(
            work, ca_crt, ca_key, "ec_wild", key_type="ec", san="DNS:*.wild.test", cn="wild.test"
        )
        other_crt, other_key = gen_leaf_cert(
            work, ca_crt, ca_key, "rsa_other", key_type="rsa", san="DNS:game.test", cn="game.test"
        )
        cn_only_crt, cn_only_key = gen_leaf_cert(
            work, ca_crt, ca_key, "cn_only", key_type="rsa", san=None, cn="game.test"
        )
        expired_crt, expired_key = gen_leaf_cert(
            work, ca_crt, ca_key, "expired", key_type="rsa", san="DNS:game.test",
            not_before_offset_days=-10, not_after_offset_days=-1,
        )
        future_crt, future_key = gen_leaf_cert(
            work, ca_crt, ca_key, "future", key_type="rsa", san="DNS:game.test",
            not_before_offset_days=2, not_after_offset_days=30,
        )

        tls1 = DynamicTlsServer(live1, fault1)
        tls2 = DynamicTlsServer(live2, fault2)
        try:
            write_docker_shim(
                bin_dir,
                {
                    "apisix-c1": {"live_dir": str(live1), "fault_file": str(fault1)},
                    "apisix-c2": {"live_dir": str(live2), "fault_file": str(fault2)},
                },
            )
            env = dict(os.environ)
            env.pop("INGRESS_FILE_OWNER", None)
            env.pop("INGRESS_FILE_GROUP", None)
            env["APISIX_GROUP_ADD"] = "636"
            if sys.platform.startswith("linux"):
                if os.geteuid() == 0:
                    env["INGRESS_FILE_OWNER"] = "636:636"
                elif os.geteuid() != 636:
                    env["INGRESS_FILE_GROUP"] = env["APISIX_GROUP_ADD"] = str(os.getgid())
            default_mode = 0o640 if "INGRESS_FILE_GROUP" in env else 0o600
            env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
            env["INGRESS_HOME"] = str(home)
            env["INGRESS_SSL_CAFILE"] = str(ca_crt)
            env["INGRESS_PROBE_TIMEOUT_SEC"] = "1.5"
            env["INGRESS_POST_REV_SETTLE_SEC"] = "0.1"

            # 1. 禁止未设置 INGRESS_HOME 回落 .local；拒绝将 INGRESS_HOME / --out-dir / local live 指向程序仓库目录内
            no_home_env = dict(env)
            no_home_env.pop("INGRESS_HOME", None)
            res_no_home = run_ctl(no_home_env, "render", "--init", expect_ok=False)
            assert "INGRESS_HOME" in res_no_home.stderr
            assert not (CTL_SH.parent / ".local").exists()

            in_repo_home = INFRA_ROOT / "ingress" / "leaked_home"
            in_repo_env = dict(env, INGRESS_HOME=str(in_repo_home))
            res_in_repo = run_ctl(in_repo_env, "render", "--init", expect_ok=False)
            assert "禁止指向程序仓库目录内" in res_in_repo.stderr
            assert not in_repo_home.exists()

            # 相对路径 INGRESS_HOME 必须拒绝（消除 --project-dir 与 CWD 解析分歧）
            rel_env = dict(env, INGRESS_HOME="relative_ingress_home")
            res_rel = run_ctl(rel_env, "render", "--init", expect_ok=False)
            assert "绝对路径" in res_rel.stderr

            # 软链绕过守卫：INGRESS_HOME 在仓外，但 certs 或 certs/<ssl_id> 软链指回程序仓内必须被 ssl-set 拒绝且零私钥落盘
            symlink_home = Path(tmp) / "symlink_home"
            symlink_home.mkdir()
            symlink_env = dict(env, INGRESS_HOME=str(symlink_home))
            run_ctl(symlink_env, "render", "--init")
            leaked_certs = INFRA_ROOT / "ingress" / f".tmp_leaked_certs_{os.getpid()}"
            leaked_certs.mkdir(parents=True, exist_ok=True)
            try:
                os.symlink(str(leaked_certs), str(symlink_home / "certs"))
                res_sym = run_ctl(
                    symlink_env,
                    "ssl-set",
                    "main",
                    str(rsa_crt),
                    str(rsa_key),
                    "game.test",
                    "--render-only",
                    expect_ok=False,
                )
                assert "禁止指向程序仓库目录内" in res_sym.stderr
                assert list(leaked_certs.rglob("*")) == [], f"私钥不应写入程序仓: {list(leaked_certs.rglob('*'))}"

                # certs 为正常目录，但 certs/<ssl_id> 软链指向程序仓内同样必须拒绝
                (symlink_home / "certs").unlink()
                (symlink_home / "certs").mkdir()
                os.symlink(str(leaked_certs), str(symlink_home / "certs" / "main"))
                res_sym2 = run_ctl(
                    symlink_env,
                    "ssl-set",
                    "main",
                    str(rsa_crt),
                    str(rsa_key),
                    "game.test",
                    "--render-only",
                    expect_ok=False,
                )
                assert "禁止指向程序仓库目录内" in res_sym2.stderr
                assert list(leaked_certs.rglob("*")) == [], f"私钥不应写入程序仓: {list(leaked_certs.rglob('*'))}"
            finally:
                shutil.rmtree(leaked_certs, ignore_errors=True)

            run_ctl(env, "render", expect_ok=False)
            run_ctl(env, "status", expect_ok=False)
            run_ctl(env, "gate-add", "demo", "1", "gate", "10.0.1.11:19101", expect_ok=False)

            # 2. 初始化中断后仅残留 state/.ctl.lock（含陈旧 mtime）仍允许 render --init 重试；完成后禁止重复 --init
            (home / "state").mkdir(parents=True, exist_ok=True)
            stale_lock = home / "state" / ".ctl.lock"
            stale_lock.write_text("pid=99999 ts=100\n", encoding="utf-8")
            os.utime(stale_lock, (100, 100))

            run_ctl(env, "render", "--init")
            routes_doc = json.loads((home / "state" / "routes.json").read_text(encoding="utf-8"))
            assert routes_doc == {"version": 2, "areas": {}}
            init_live = home / "live" / "apisix.json"
            init_doc = json.loads(init_live.read_text(encoding="utf-8"))
            assert len(init_doc["routes"]) == 1 and init_doc["routes"][0]["id"] == "_ingress_meta"
            assert file_mode(init_live) == default_mode
            assert file_mode(home / "live" / "ssl_metrics.prom") == 0o644

            # --out-dir 指向程序仓内路径也必须被拒绝且不落盘
            in_repo_out = INFRA_ROOT / "ingress" / "leaked_live"
            res_out_repo = run_ctl(env, "render", "--out-dir", str(in_repo_out), expect_ok=False)
            assert "禁止指向程序仓库目录内" in res_out_repo.stderr
            assert not in_repo_out.exists()

            # hosts.list 中 local live 指向程序仓内路径也必须被拒绝
            (home / "state" / "hosts.list").write_text(
                f"local name=bad-in-repo live={in_repo_out} container=apisix-c1 tls=127.0.0.1:{tls1.port}\n",
                encoding="utf-8",
            )
            res_host_repo = run_ctl(env, "apply", expect_ok=False)
            assert "禁止指向程序仓库目录内" in res_host_repo.stderr
            assert not in_repo_out.exists()
            (home / "state" / "hosts.list").unlink()

            # 重复 --init 必须被拒，普通 render 允许续完/重渲染
            run_ctl(env, "render", "--init", expect_ok=False)
            run_ctl(env, "render")
            st_no_hosts = run_ctl(env, "status", expect_ok=False)
            assert "hosts.list" in st_no_hosts.stderr

            # 3. 严格输入校验：APP_NAME（禁止 '-'）、area_id、Gate 节点名、上游私网 IPv4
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

            # 4. 证书校验 + 正常导入 + 首个 gate-add（验证无 proxy-rewrite，完整路径原样转发）
            run_ctl(env, "ssl-set", "main", str(rsa_crt), str(other_key), "game.test", "--render-only", expect_ok=False)
            run_ctl(env, "ssl-set", "main", str(cn_only_crt), str(cn_only_key), "game.test", "--render-only", expect_ok=False)
            run_ctl(env, "ssl-set", "main", str(expired_crt), str(expired_key), "game.test", "--render-only", expect_ok=False)
            run_ctl(env, "ssl-set", "main", str(future_crt), str(future_key), "game.test", "--render-only", expect_ok=False)
            run_ctl(env, "ssl-set", "main", str(rsa_crt), str(rsa_key), "other.test", "--render-only", expect_ok=False)

            run_ctl(env, "ssl-set", "rsa_main", str(rsa_crt), str(rsa_key), "game.test", "--render-only")
            run_ctl(env, "ssl-set", "dup_conflict", str(rsa_crt), str(rsa_key), "game.test", "--render-only", expect_ok=False)
            assert not (home / "certs" / "dup_conflict").exists()
            run_ctl(env, "ssl-set", "ec_wild", str(ec_crt), str(ec_key), "*.wild.test", "--render-only")

            # 5. 双接入机 apply + gate-add / gate-move / gate-remove 幂等、冲突、防旧地址误删、mtime 递增与权限验证
            (home / "state" / "hosts.list").write_text(
                f"local name=apisix-1 live={live1} container=apisix-c1 tls=127.0.0.1:{tls1.port}\n"
                f"local name=apisix-2 live={live2} container=apisix-c2 tls=127.0.0.1:{tls2.port}\n",
                encoding="utf-8",
            )
            run_ctl(env, "apply")
            invalid_env = dict(env, INGRESS_FILE_OWNER="invalid")
            failed = run_ctl(invalid_env, "gate-add", "demo", "1", "gate", "10.0.1.11:19101", expect_ok=False)
            assert "INGRESS_FILE_OWNER" in failed.stderr
            assert not (home / "state" / "deploy.state").exists()
            assert json.loads((home / "state" / "routes.json").read_text())["areas"] == {}
            run_ctl(env, "gate-add", "demo", "1", "gate", "10.0.1.11:19101")
            rendered_doc = json.loads((live1 / "apisix.json").read_text(encoding="utf-8"))
            demo_route = next(r for r in rendered_doc["routes"] if r["id"] == "game-demo-area-1")
            assert demo_route["uri"] == "/g/demo/area_1/ws"
            assert "proxy-rewrite" not in demo_route["plugins"], "必须移除 proxy-rewrite，按原路径转发"

            assert (live2 / "apisix.json").read_bytes() == (live1 / "apisix.json").read_bytes()
            assert file_mode(live1 / "apisix.json") == default_mode
            mtime_first = int((live1 / "apisix.json").stat().st_mtime)

            run_ctl(env, "gate-add", "demo", "1", "gate", "10.0.1.11:19101")
            run_ctl(env, "gate-add", "demo", "1", "gate", "10.0.1.99:19101", expect_ok=False)
            run_ctl(env, "gate-add", "other_game", "1", "gate", "10.0.1.11:19101", expect_ok=False)

            grp_env = dict(env)
            if sys.platform != "darwin" or os.getgid() != 20:
                grp_env.pop("INGRESS_FILE_OWNER", None)
                grp_env["INGRESS_FILE_GROUP"] = grp_env["APISIX_GROUP_ADD"] = str(os.getgid())
            group_mode = 0o640 if "INGRESS_FILE_GROUP" in grp_env else default_mode
            run_ctl(grp_env, "gate-add", "demo", "1", "gate_2", "172.16.1.12:19102")
            mtime_second = int((live1 / "apisix.json").stat().st_mtime)
            assert mtime_second >= mtime_first + 1
            assert file_mode(live1 / "apisix.json") == group_mode
            assert file_mode(live1 / "apisix.json.prev") == group_mode
            assert file_mode(live1 / "ssl_metrics.prom") == 0o644
            st_out = run_ctl(env, "status")
            assert "gate=10.0.1.11:19101" in st_out.stdout and "gate_2=172.16.1.12:19102" in st_out.stdout

            run_ctl(env, "gate-move", "demo", "1", "gate_missing", "10.0.1.11:19101", "192.168.1.20:19105", expect_ok=False)
            run_ctl(env, "gate-move", "demo", "1", "gate", "10.0.1.99:19101", "192.168.1.20:19105", expect_ok=False)
            run_ctl(env, "gate-move", "demo", "1", "gate", "10.0.1.11:19101", "172.16.1.12:19102", expect_ok=False)
            run_ctl(env, "gate-move", "demo", "1", "gate", "10.0.1.11:19101", "192.168.1.20:19105")
            run_ctl(env, "gate-move", "demo", "1", "gate", "10.0.1.11:19101", "192.168.1.20:19105")
            assert file_mode(live1 / "apisix.json") == default_mode
            assert file_mode(live1 / "apisix.json.prev") == default_mode

            run_ctl(env, "gate-remove", "demo", "1", "gate", "10.0.1.11:19101", expect_ok=False)
            run_ctl(env, "gate-remove", "demo", "1", "gate_2", "172.16.1.12:19102")
            run_ctl(env, "gate-remove", "demo", "1", "gate_2", "172.16.1.12:19102")

            # 6. 并发文件锁与双进程并发修改保护
            lock_fd = os.open(str(home / "state" / ".ctl.lock"), os.O_CREAT | os.O_RDWR, 0o600)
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

            # 7. 名单缺失、损坏或非法结构均在写入和分发前失败（保留 hosts.list、live 与 certs 不变）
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
            run_ctl(env, "ssl-set", "rsa_main", str(other_crt), str(other_key), "game.test", expect_ok=False)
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

            # 8. 故障熔断、自动回滚（核验回滚权限 0600/0640）、未收敛拦截与 apply 恢复
            rev_before_fault = json.loads((live1 / "apisix.json").read_text(encoding="utf-8"))["routes"][-1]["plugins"]["mocking"]["response_example"]
            fault1.write_text(json.dumps({"drop_upstream_id": "up-demo-area-3"}), encoding="utf-8")
            fail_add = run_ctl(grp_env, "gate-add", "demo", "3", "gate", "10.0.3.11:19101", expect_ok=False)
            assert "ROLLBACK OK" in fail_add.stderr
            assert json.loads((live1 / "apisix.json").read_text(encoding="utf-8"))["routes"][-1]["plugins"]["mocking"]["response_example"] == rev_before_fault
            assert json.loads((live2 / "apisix.json").read_text(encoding="utf-8"))["routes"][-1]["plugins"]["mocking"]["response_example"] == rev_before_fault
            assert file_mode(live1 / "apisix.json") == group_mode
            assert (home / "state" / "deploy.state").is_file()

            for blocked_args in (
                ("gate-add", "demo", "1", "gate", "192.168.1.20:19105"),
                ("gate-move", "demo", "1", "gate", "192.168.1.20:19105", "192.168.1.20:19105"),
                ("gate-remove", "demo", "99", "gate_none", "10.0.9.1:19101"),
                ("ssl-set", "rsa_main", str(other_crt), str(other_key), "game.test"),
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

            # 9. 落盘中断恢复 -> apply 按磁盘完整名单收敛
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

            # 10. TLS 证书指纹不匹配 -> 第 2 台自动回滚并进入未收敛态，修复后 apply 收敛
            fault2.write_text(
                json.dumps({"override_sni": "game.test", "override_cert": str(rsa_crt), "override_key": str(rsa_key)}),
                encoding="utf-8",
            )
            fail_ssl = run_ctl(env, "ssl-set", "rsa_main", str(other_crt), str(other_key), "game.test", expect_ok=False)
            assert "TLS 握手核验失败" in fail_ssl.stderr and "ROLLBACK OK" in fail_ssl.stderr
            fault2.unlink()
            run_ctl(env, "apply")
            run_ctl(env, "status")

            # 11. 移除全部大区的最后一台 Gate -> 保留合法 version 2 空名单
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

            # 12. 只读程序目录 + 仓外显式 INGRESS_HOME 隔离验收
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
                assert file_mode(shared_home / "live" / "apisix.json") == default_mode
                assert not (ro_ingress / ".local").exists()
            finally:
                os.chmod(ro_ingress, 0o755)
                for p in ro_ingress.rglob("*"):
                    os.chmod(p, 0o644 if p.is_file() else 0o755)

            # 13. check-perms 只读权限预检：不创建目录或锁文件；覆盖 Linux 非 root / 属组 / APISIX_GROUP_ADD / macOS staff 边界
            sys.path.insert(0, str(CTL_SH.parent))
            import apisix_ctl

            def expect_perm_err(**kw) -> str:
                try:
                    apisix_ctl.validate_perm_policy_for_runtime(**kw)
                except apisix_ctl.CtlError as exc:
                    return str(exc)
                raise AssertionError(f"期望权限预检失败: {kw}")

            assert apisix_ctl.validate_perm_policy_for_runtime(
                platform_name="linux", euid=0, user_gids={0},
                owner_spec="636:636", group_spec="", apisix_group_add="636",
            ) == (636, 636, 0o600)
            for uid in (0, 1000):
                assert "uid 636" in expect_perm_err(
                    platform_name="linux", euid=uid, user_gids={uid},
                    owner_spec=f"{uid}:{uid}", group_spec="", apisix_group_add="636",
                )
            assert "非 root" in expect_perm_err(
                platform_name="linux", euid=1000, user_gids={1000},
                owner_spec="636:636", group_spec="", apisix_group_add="636",
            )
            assert "uid 636" in expect_perm_err(
                platform_name="linux", euid=1000, user_gids={1000},
                owner_spec="", group_spec="", apisix_group_add="636",
            )
            assert "APISIX_GROUP_ADD" in expect_perm_err(
                platform_name="linux", euid=1000, user_gids={1000, 2000},
                owner_spec="", group_spec="2000", apisix_group_add="636",
            )
            assert apisix_ctl.validate_perm_policy_for_runtime(
                platform_name="linux", euid=1000, user_gids={1000, 2000},
                owner_spec="", group_spec="2000", apisix_group_add="2000",
            ) == (-1, 2000, 0o640)
            assert "staff" in expect_perm_err(
                platform_name="darwin", euid=501, user_gids={20},
                owner_spec="", group_spec="20", apisix_group_add="20",
            )
            assert apisix_ctl.validate_perm_policy_for_runtime(
                platform_name="darwin", euid=501, user_gids={20},
                owner_spec="", group_spec="", apisix_group_add="636",
            ) == (-1, -1, 0o600)

            uncreated_home = root / "not_created_yet"
            cp_env = dict(os.environ)
            cp_env.pop("INGRESS_FILE_OWNER", None)
            cp_env.pop("INGRESS_FILE_GROUP", None)
            cp_env["INGRESS_HOME"] = str(uncreated_home)
            if os.geteuid() not in (0, 636):
                bad_owner_env = dict(cp_env)
                bad_owner_env["INGRESS_FILE_OWNER"] = "636:636"
                res_bo = run_ctl(bad_owner_env, "check-perms", expect_ok=False)
                assert "非 root" in res_bo.stderr
                assert not uncreated_home.exists()
            if sys.platform == "darwin":
                run_ctl(cp_env, "check-perms")
                assert not uncreated_home.exists()

            print("apisix-ctl.sh 离线单测全部通过（含仓外私钥路径守卫与 13 组核心场景）")
        finally:
            tls1.close()
            tls2.close()


if __name__ == "__main__":
    main()
PY
