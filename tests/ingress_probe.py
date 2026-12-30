#!/usr/bin/env python3
"""APISIX + 真实 gate/game/center 端到端 WSS/Protobuf 探针。

公共 WS/Protobuf 帧编解码与 Gate 探活原语通过 PYTHONPATH 从游戏仓 server/tests/lib/ws_client.py 导入；
本文件仅承载 APISIX 接入层联调专用辅助与全部 11 项真实容器验收场景。
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time
import urllib.request
from typing import Any

from ws_client import (
    WssGameClient,
    decode_kick_push,
    decode_notice_push,
    encode_reconnect_req,
    wait_gate_healthy,
    wait_gate_ws_listening,
)


def call_center_admin(admin_port: int, secret: str, command: str, body_obj: dict[str, Any]) -> dict[str, Any]:
    path = f"/admin/{command}"
    body = json.dumps(body_obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    ts = str(int(time.time()))
    nonce = secrets.token_hex(12)
    body_sha = hashlib.sha256(body).hexdigest()
    canonical = f"POST\n{path}\n\n{ts}\n{nonce}\n{body_sha}"
    sig = hmac.new(secret.encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256).hexdigest()
    req = urllib.request.Request(
        f"http://127.0.0.1:{admin_port}{path}",
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "x-timestamp": ts,
            "x-nonce": nonce,
            "x-signature": sig,
        },
    )
    with urllib.request.urlopen(req, timeout=5) as resp:
        return json.loads(resp.read().decode("utf-8"))


def get_login_audits(game_container: str) -> list[dict[str, Any]]:
    out = subprocess.check_output(["docker", "logs", game_container], text=True, stderr=subprocess.STDOUT)
    events: list[dict[str, Any]] = []
    for line in out.splitlines():
        idx = line.find("[audit] ")
        if idx < 0:
            continue
        try:
            obj = json.loads(line[idx + 8 :])
        except Exception:
            continue
        if obj.get("event") == "login" and isinstance(obj.get("fields"), dict):
            events.append(obj["fields"])
    return events


def wait_login_audit(game_container: str, account: str, timeout: float = 5.0) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for ev in reversed(get_login_audits(game_container)):
            if ev.get("account") == account:
                return ev
        time.sleep(0.1)
    raise AssertionError(f"未在 {game_container} 日志中找到 account={account} 的 login audit")


def run_ctl(env: dict[str, str], ctl_sh: str, *args: str, expect_ok: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(["sh", ctl_sh, *args], env=env, text=True, capture_output=True, check=False)
    if expect_ok and proc.returncode != 0:
        raise AssertionError(f"ctl 失败 {args}: rc={proc.returncode}\n{proc.stdout}\n{proc.stderr}")
    if not expect_ok and proc.returncode == 0:
        raise AssertionError(f"ctl 应失败却成功 {args}\n{proc.stdout}\n{proc.stderr}")
    return proc


def docker_exec_http(container: str, port: int, path: str) -> tuple[int, str]:
    bash_cmd = (
        f"exec 3<>/dev/tcp/127.0.0.1/{port} && "
        f"printf 'GET {path} HTTP/1.0\\r\\nHost: 127.0.0.1\\r\\n\\r\\n' >&3 && cat <&3"
    )
    proc = subprocess.run(
        ["docker", "exec", container, "/bin/bash", "-c", bash_cmd],
        text=True,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"docker exec http failed: {proc.stderr}")
    sep = "\r\n\r\n" if "\r\n\r\n" in proc.stdout else "\n\n"
    head, body = proc.stdout.split(sep, 1)
    status = int(head.splitlines()[0].split()[1])
    return status, body


def wait_skynet_healthy(container: str, port: int, timeout: float = 45.0) -> float:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            proc = subprocess.run(
                [
                    "docker", "exec", container,
                    "../skynet_base/bin/lua", "../skynet_base/deploy/healthcheck.lua", str(port),
                ],
                capture_output=True,
                timeout=10,
                check=False,
            )
            if proc.returncode == 0:
                return time.monotonic()
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.3)
    raise AssertionError(f"等待 {container}:{port} /healthz 就绪超时")


def main() -> None:
    cfg = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    ctl_sh = cfg["ctl_sh"]
    cafile = cfg["ca_crt"]
    ap1_port = int(cfg["apisix1_port"])
    ap2_port = int(cfg["apisix2_port"])
    ap1_c = cfg["apisix1_container"]
    ap2_c = cfg["apisix2_container"]
    ap1_ip = cfg["apisix1_ip"]
    game_c = cfg["game_container"]
    gate1_c = cfg["gate1_container"]
    gate2_c = cfg["gate2_container"]
    gate1_addr = cfg["gate1_addr"]
    gate2_addr = cfg["gate2_addr"]
    gate2_move_ip = cfg["gate2_move_ip"]
    gate2_move_addr = cfg["gate2_move_addr"]
    gate1_direct_port = int(cfg["gate1_direct_port"])
    mongo_c = cfg["mongo_container"]
    mongo_pw = cfg["mongo_pw"]
    redis_c = cfg["redis_container"]
    center_admin_port = int(cfg["center_admin_port"])
    admin_secret = cfg["admin_secret"]
    sni = cfg["sni"]
    app_name = "skynet_game"
    area_id = "1"
    ws_path = f"/g/{app_name}/area_{area_id}/ws"
    expected_mode = int(cfg["expected_json_mode"], 8)
    ctl_env = dict(os.environ)
    ctl_env["INGRESS_HOME"] = cfg["ingress_home"]
    ctl_env["INGRESS_SSL_CAFILE"] = cafile

    def assert_live1_mode() -> None:
        m = os.stat(Path(cfg["live1_dir"]) / "apisix.json").st_mode & 0o777
        assert m == expected_mode, f"live1/apisix.json 权限期望 {oct(expected_mode)}，实际 {oct(m)}"

    def mongo_account_exists(account: str) -> bool:
        out = subprocess.check_output(
            [
                "docker", "exec", mongo_c, "mongosh", "--quiet",
                "-u", "root", "-p", mongo_pw, "--authenticationDatabase", "admin",
                f"{app_name}_{area_id}",
                "--eval", f"print(db.accounts.countDocuments({{account:{json.dumps(account)}}}))",
            ],
            text=True,
        ).strip()
        return int(out.splitlines()[-1]) > 0

    # === 场景 2：空名单未登记返 404 -> gate-add 首次登记 gate_1 -> 真实 WSS 原路径转发 + 防伪造真实 IP ===
    print("[Scenario 2] 空名单 404 -> gate-add 首次登记 -> 真实 WSS 原路径登录/Ready/推送 + 防伪造真实 IP...")
    c_pre = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
    assert c_pre.connect() == 404, "空名单尚未登记前应返回 404"
    run_ctl(ctl_env, ctl_sh, "gate-add", app_name, area_id, "gate_1", gate1_addr)
    assert_live1_mode()

    c1 = WssGameClient(
        "127.0.0.1", ap1_port, ws_path,
        sni=sni, cafile=cafile,
        extra_headers={"X-Forwarded-For": "1.2.3.4", "X-Real-IP": "5.6.7.8"},
    )
    assert c1.connect() == 101
    lres1, _ = c1.login_and_ready("s2_user", 1)
    assert lres1["player_id"]
    c1.ping()
    ev_s2 = wait_login_audit(game_c, "s2_user")
    assert ev_s2["gate_node"] == "gate_1", f"unexpected gate_node: {ev_s2}"
    assert ev_s2["ip"] not in ("1.2.3.4", "5.6.7.8", "", ap1_ip), (
        f"真实 IP 防伪造或 trust_proxy 失效: audit_ip={ev_s2['ip']!r} apisix_ip={ap1_ip!r}"
    )
    bc_res = call_center_admin(
        center_admin_port, admin_secret, "broadcast",
        {"operator": "ingress_test", "server_id": 1, "title": "hi", "content": "s2-push"},
    )
    assert bc_res.get("ok") is True
    push_fr = c1.recv_frame(timeout=5.0)
    assert push_fr["name"] == "SystemNoticePush"
    assert decode_notice_push(push_fr["payload"])["content"] == "s2-push"
    print(f"  OK: 原路径 {ws_path} 登录与推送通过，client_ip={ev_s2['ip']} (ignored forged headers)")

    # === 场景 3：未登记路径、外部 /_ingress/rev 与直连 Gate 错区/异游戏同区/裸 /ws 路径全部拒绝且零建角写档 ===
    print("[Scenario 3] 路径严格隔离（APISIX 404 + 直连 Gate 错区/异游戏同区/裸 /ws 断开且零建角）...")
    for ap_bad in ("/g/other_game/area_1/ws", f"/g/{app_name}/area_2/ws", "/ws", "/_ingress/rev"):
        c_404 = WssGameClient("127.0.0.1", ap1_port, ap_bad, sni=sni, cafile=cafile)
        assert c_404.connect() == 404, f"APISIX 路径 {ap_bad} 应返回 404"

    c_dir_ok = WssGameClient("127.0.0.1", gate1_direct_port, ws_path, use_tls=False)
    assert c_dir_ok.connect() == 101
    c_dir_ok.login_and_ready("s3_direct_ok", 1)
    c_dir_ok.close()

    for idx, bad_direct in enumerate(("/ws", f"/g/{app_name}/area_2/ws", "/g/other_game/area_1/ws"), start=1):
        bad_acc = f"s3_bad_path_{idx}"
        c_bad = WssGameClient("127.0.0.1", gate1_direct_port, bad_direct, use_tls=False, timeout=3.0)
        login_succeeded = False
        try:
            st = c_bad.connect()
            if st == 101:
                try:
                    c_bad.login_and_ready(bad_acc, 1)
                    login_succeeded = True
                except (EOFError, ConnectionError, OSError, RuntimeError, TimeoutError):
                    pass
        except (EOFError, ConnectionError, OSError, RuntimeError, TimeoutError):
            pass
        finally:
            c_bad.close()
        assert not login_succeeded, f"直连 Gate 错路径 {bad_direct} 不应登录成功"
        assert not mongo_account_exists(bad_acc), f"直连 Gate 错路径 {bad_direct} 不得建角或写档"
    print("  OK: 正确路径直连与转发均可登录，错区、异游戏同区与裸 /ws 均断开且无建角写档")

    # === 场景 4：在线 gate-add 增加 gate_2 与双网关分流，老连接 c1 不断线 ===
    print("[Scenario 4] 在线 gate-add gate_2 与双 gate 分流（老连接不断）...")
    wait_gate_healthy(gate2_c, timeout=30.0)
    wait_gate_ws_listening(gate2_c, expected=1, timeout=30.0)
    run_ctl(ctl_env, ctl_sh, "gate-add", app_name, area_id, "gate_2", gate2_addr)
    c1.ping()
    seen_gates: set[str] = set()
    kept_clients: list[WssGameClient] = []
    for i in range(10):
        cl = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
        assert cl.connect() == 101
        acc = f"s4_u_{i}"
        cl.login_and_ready(acc, 1)
        ev = wait_login_audit(game_c, acc)
        seen_gates.add(ev["gate_node"])
        kept_clients.append(cl)
    for cl in kept_clients:
        cl.close()
    assert seen_gates == {"gate_1", "gate_2"}, f"未同时分流到双 gate: {seen_gates}"
    print(f"  OK: 老连接存活且新连接分流覆盖 {sorted(seen_gates)}")

    # === 场景 5：在线 gate-remove 摘除 gate_1 + 摘除后重启不回池 + 防回流 + 停服自动重连补发消息 ===
    print("[Scenario 5] 在线 gate-remove gate_1 + 摘除后重启不回池 + 防回流 + 停服重连补发消息...")
    run_ctl(ctl_env, ctl_sh, "gate-remove", app_name, area_id, "gate_1", gate1_addr)
    c1.ping()
    for i in range(6):
        cl = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
        assert cl.connect() == 101
        acc = f"s5_only_g2_{i}"
        cl.login_and_ready(acc, 1)
        ev = wait_login_audit(game_c, acc)
        assert ev["gate_node"] == "gate_2", f"摘除 gate_1 后新连接不应再进 gate_1: {ev}"
        cl.close()

    subprocess.run(["docker", "stop", gate2_c], check=True, capture_output=True)
    c_fail = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
    try:
        st = c_fail.connect()
        assert st in (502, 503, 504), f"停掉 gate_2 后新连接应失败，实际 HTTP {st}"
    except (OSError, RuntimeError):
        pass
    c1.ping()

    subprocess.run(["docker", "start", gate2_c], check=True, capture_output=True)
    wait_gate_healthy(gate2_c, timeout=30.0)
    wait_gate_ws_listening(gate2_c, expected=1, timeout=30.0)

    stop_proc = subprocess.Popen(["docker", "stop", gate1_c], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    kick_fr = c1.recv_frame(timeout=10.0)
    assert kick_fr["name"] == "KickPush", f"期望 KickPush 实际 {kick_fr}"
    kinfo = decode_kick_push(kick_fr["payload"])
    assert kinfo["reason"] == 4003 and kinfo["fatal"] is False, f"期望 KICK_GATE_SHUTDOWN 非致命踢出: {kinfo}"
    saved_pid = lres1["player_id"]
    saved_token = lres1["resume_token"]
    saved_last_sid = c1.last_sid
    c1.close()
    stop_proc.wait(timeout=15)

    bc2 = call_center_admin(
        center_admin_port, admin_secret, "broadcast",
        {"operator": "ingress_test", "server_id": 1, "title": "missed", "content": "during-gate1-stop"},
    )
    assert bc2.get("ok") is True

    c1_re = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
    assert c1_re.connect() == 101
    rec_fr, rec_pushes = c1_re.request("ReconnectReq", encode_reconnect_req(saved_pid, saved_token, saved_last_sid))
    assert rec_fr["code"] == 0, f"ReconnectReq 失败: {rec_fr}"
    replayed = any(
        p["name"] == "SystemNoticePush" and decode_notice_push(p["payload"])["content"] == "during-gate1-stop"
        for p in rec_pushes
    )
    if not replayed:
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and not replayed:
            fr = c1_re.recv_frame(timeout=max(0.2, deadline - time.monotonic()))
            if fr["name"] == "SystemNoticePush" and decode_notice_push(fr["payload"])["content"] == "during-gate1-stop":
                replayed = True
    assert replayed, "重连到 gate_2 后未收到断线期间的补发消息"
    c1_re.close()

    subprocess.run(["docker", "start", gate1_c], check=True, capture_output=True)
    wait_gate_healthy(gate1_c, timeout=30.0)
    wait_gate_ws_listening(gate1_c, expected=1, timeout=30.0)
    for i in range(6):
        cl = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
        assert cl.connect() == 101
        acc = f"s5_removed_no_reenter_{i}"
        cl.login_and_ready(acc, 1)
        ev = wait_login_audit(game_c, acc)
        assert ev["gate_node"] == "gate_2", f"已摘除的 gate_1 重启后不应自动回池: {ev}"
        cl.close()

    run_ctl(ctl_env, ctl_sh, "gate-add", app_name, area_id, "gate_1", gate1_addr)
    print("  OK: 在线摘除、重连补帧与摘除后重启不回池全部通过")

    # === 场景 5b：同名 gate-move 换址迁移 ===
    print("[Scenario 5b] 同名 gate_2 迁机换址（gate-move）与双接入机转发 + 旧地址复用...")
    old_gate2_addr = gate2_addr
    subprocess.run(["docker", "stop", gate2_c], check=True, capture_output=True)
    subprocess.run(["docker", "rm", "-f", gate2_c], check=True, capture_output=True)
    subprocess.run(
        [
            "docker", "run", "-d", "--name", gate2_c,
            "--network", cfg["net_name"], "--network-alias", "gate_2", "--ip", gate2_move_ip,
            "-e", "SKYNET_CFG_OVERRIDE=/opt/test-cfg/gate2_override.lua",
            "-e", f"APP_NAME={app_name}", "-e", f"AREA_ID={area_id}", "-e", "NODE_NAME=gate_2",
            "-e", "CLUSTER_ADVERTISE_ADDR=gate_2:19001",
            "-e", "REDIS_HOST=redis", "-e", "REDIS_PASSWORD_FILE=/run/secrets/redis.password",
            "-v", f"{cfg['cfg_dir']}:/opt/test-cfg:ro",
            "-v", f"{cfg['secrets_dir']}:/run/secrets:ro",
            cfg["gate_image"],
        ],
        check=True,
        capture_output=True,
    )
    wait_gate_healthy(gate2_c, timeout=30.0)
    wait_gate_ws_listening(gate2_c, expected=1, timeout=30.0)
    run_ctl(ctl_env, ctl_sh, "gate-move", app_name, area_id, "gate_2", old_gate2_addr, gate2_move_addr)
    gate2_addr = gate2_move_addr

    for ap_label, ap_p in (("apisix-1", ap1_port), ("apisix-2", ap2_port)):
        hit_g2 = False
        kept_mv: list[WssGameClient] = []
        for i in range(10):
            cl = WssGameClient("127.0.0.1", ap_p, ws_path, sni=sni, cafile=cafile)
            assert cl.connect() == 101
            acc = f"s5b_{ap_label}_{i}"
            cl.login_and_ready(acc, 1)
            ev = wait_login_audit(game_c, acc)
            kept_mv.append(cl)
            if ev["gate_node"] == "gate_2":
                hit_g2 = True
                break
        for cl in kept_mv:
            cl.close()
        assert hit_g2, f"gate-move 后 {ap_label} 未将流量转发至新地址 gate_2 ({gate2_move_addr})"

    run_ctl(ctl_env, ctl_sh, "gate-add", "reuse_app", "9", "gate_reuse", old_gate2_addr)
    run_ctl(ctl_env, ctl_sh, "gate-remove", "reuse_app", "9", "gate_reuse", old_gate2_addr)
    print(f"  OK: gate_2 迁移 {old_gate2_addr} -> {gate2_move_addr}，双 APISIX 实测转发且旧地址可复用")

    # === 场景 6：强杀重启、无可用 Game 重启与运行中全失联的 TCP 主动探活摘流及恢复窗口 ===
    print("[Scenario 6] 强杀 gate_2、无可用 Game 重启及运行中全失联的 TCP 探活摘流与恢复验收...")
    for _ in range(48):
        w = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile, timeout=3.0)
        if w.connect() == 101:
            w.close()
    time.sleep(1.5)
    subprocess.run(["docker", "kill", gate2_c], check=True, capture_output=True)
    time.sleep(13.0)
    for i in range(6):
        cl = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile, timeout=8.0)
        assert cl.connect() == 101
        acc = f"s6_after_kill_{i}"
        cl.login_and_ready(acc, 1)
        ev = wait_login_audit(game_c, acc)
        assert ev["gate_node"] == "gate_1", f"强杀 gate_2 后应全部落到 gate_1: {ev}"
        cl.close()
    print("  OK: 6a 强杀 gate_2 后在识别窗口内自动剔除，后续连接 100% 落到 gate_1")

    subprocess.run(
        [
            "docker", "exec", "-e", f"REDISCLI_AUTH={cfg['redis_pw']}",
            redis_c, "redis-cli", "DEL", f"{app_name}_{area_id}:lock:boot:gate_2",
        ],
        check=True,
        capture_output=True,
    )
    subprocess.run(["docker", "start", gate2_c], check=True, capture_output=True)
    t_healthz = wait_gate_healthy(gate2_c, timeout=30.0)
    t_ws_listen = wait_gate_ws_listening(gate2_c, expected=1, timeout=30.0)
    ready_to_listen = max(0.0, t_ws_listen - t_healthz)
    recovered_g2 = False
    attempt = 0
    while time.monotonic() - t_ws_listen <= 12.0:
        attempt += 1
        cl = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
        if cl.connect() == 101:
            acc = f"s6_rec_{attempt}"
            cl.login_and_ready(acc, 1)
            ev = wait_login_audit(game_c, acc)
            cl.close()
            if ev["gate_node"] == "gate_2":
                recovered_g2 = True
                break
        time.sleep(1.0)
    assert recovered_g2, "gate_2 开放 WS 监听后 12 秒内 APISIX 未恢复向其分流"
    print(
        f"  OK: 6a gate_2 进程 ready->WS 监听耗时 {ready_to_listen:.2f}s，"
        f"WS 监听后 {time.monotonic() - t_ws_listen:.2f}s 内恢复接流（<= 12s）"
    )

    # 6b) 已入池 gate_2 重启且暂时看不到任何合格 Game
    g2_override = Path(cfg["cfg_dir"]) / "gate2_override.lua"
    g2_override_orig = g2_override.read_text(encoding="utf-8")
    try:
        g2_override.write_text(
            'local base = dofile("/opt/skynet/server/deploy/config/dev.lua")\n'
            "base.gate.ws.trust_proxy = true\n"
            "base.topology = { agents_per_game = 99 }\n"
            "return base\n",
            encoding="utf-8",
        )
        os.chmod(g2_override, 0o644)
        subprocess.run(["docker", "restart", gate2_c], check=True, capture_output=True)
        wait_gate_healthy(gate2_c, timeout=30.0)
        wait_gate_ws_listening(gate2_c, expected=0, timeout=15.0)
        time.sleep(13.0)
        for i in range(6):
            cl = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile, timeout=8.0)
            assert cl.connect() == 101
            acc = f"s6b_no_game_g2_{i}"
            cl.login_and_ready(acc, 1)
            ev = wait_login_audit(game_c, acc)
            assert ev["gate_node"] == "gate_1", f"gate_2 无可用 Game 未开 WS 期间流量应 100% 落到 gate_1: {ev}"
            cl.close()
        print("  OK: 6b 已入池 gate_2 重启且看不到合格 Game 时 /healthz=200、WS 关闭，APISIX TCP 摘流并由 gate_1 接管")
    finally:
        g2_override.write_text(g2_override_orig, encoding="utf-8")
        os.chmod(g2_override, 0o644)

    subprocess.run(["docker", "restart", gate2_c], check=True, capture_output=True)
    t_h_6b = wait_gate_healthy(gate2_c, timeout=30.0)
    t_ws_6b = wait_gate_ws_listening(gate2_c, expected=1, timeout=30.0)
    recovered_6b = False
    attempt_6b = 0
    while time.monotonic() - t_ws_6b <= 12.0:
        attempt_6b += 1
        cl = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
        if cl.connect() == 101:
            acc = f"s6b_rec_{attempt_6b}"
            cl.login_and_ready(acc, 1)
            ev = wait_login_audit(game_c, acc)
            cl.close()
            if ev["gate_node"] == "gate_2":
                recovered_6b = True
                break
        time.sleep(1.0)
    assert recovered_6b, "6b gate_2 恢复 WS 监听后 12 秒内 APISIX 未恢复接流"
    print(
        f"  OK: 6b gate_2 恢复 ready->WS 耗时 {max(0.0, t_ws_6b - t_h_6b):.2f}s，"
        f"WS 监听后 {time.monotonic() - t_ws_6b:.2f}s 恢复接流"
    )

    # 6c) 运行中全部 Game 失联 -> 双 Gate 自动关闭 WS 监听 -> APISIX 摘流 -> 重拉 Game 自动恢复
    subprocess.run(["docker", "stop", game_c], check=True, capture_output=True)
    wait_gate_ws_listening(gate1_c, expected=0, timeout=30.0)
    wait_gate_ws_listening(gate2_c, expected=0, timeout=30.0)
    wait_gate_healthy(gate1_c, timeout=5.0)
    wait_gate_healthy(gate2_c, timeout=5.0)
    c_ap_alive = WssGameClient("127.0.0.1", ap1_port, f"/g/{app_name}/unregistered_6c/ws", sni=sni, cafile=cafile, timeout=5.0)
    try:
        st_ap_alive = c_ap_alive.connect()
        assert st_ap_alive == 404, f"6c 期间 APISIX 入口本身应正常存活并返回 404，实际 HTTP {st_ap_alive}"
    finally:
        c_ap_alive.close()
    c_all_down = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile, timeout=5.0)
    try:
        st_down = c_all_down.connect()
        assert st_down in (502, 503, 504), f"全部 Game 失联且双 Gate 关闭 WS 后 APISIX 应返回 502/503/504，实际 HTTP {st_down}"
    finally:
        c_all_down.close()

    t_game_restart = time.monotonic()
    subprocess.run(["docker", "start", game_c], check=True, capture_output=True)
    wait_skynet_healthy(game_c, 19202, timeout=30.0)
    t_ws_g1 = wait_gate_ws_listening(gate1_c, expected=1, timeout=30.0)
    t_ws_g2 = wait_gate_ws_listening(gate2_c, expected=1, timeout=30.0)
    t_ws_both = max(t_ws_g1, t_ws_g2)
    seen_6c: set[str] = set()
    kept_6c: list[WssGameClient] = []
    attempt_6c = 0
    while time.monotonic() - t_ws_both <= 15.0 and len(seen_6c) < 2:
        attempt_6c += 1
        cl = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile, timeout=5.0)
        st_rec = cl.connect()
        if st_rec == 101:
            acc = f"s6c_rec_{attempt_6c}"
            cl.login_and_ready(acc, 1)
            ev = wait_login_audit(game_c, acc)
            seen_6c.add(ev["gate_node"])
            kept_6c.append(cl)
            continue
        assert st_rec in (502, 503, 504), f"6c 恢复窗口内 APISIX 应返回 101 或 502/503/504，实际 HTTP {st_rec}"
        cl.close()
        time.sleep(1.0)
    for cl in kept_6c:
        cl.close()
    t_6c_done = time.monotonic()
    assert seen_6c == {"gate_1", "gate_2"}, f"6c 恢复 Game 后双 Gate 无需重启应全部恢复接流: {seen_6c}"
    print(
        f"  OK: 6c 运行中全失联双 Gate 自动摘流，重拉 Game 到双 Gate 恢复接流总耗时 {t_6c_done - t_game_restart:.2f}s"
    )

    # === 场景 7：TLS 证书热更新 + 合法同区同秒连写不断老连接 ===
    print("[Scenario 7] TLS 证书热更新与合法同区同秒连写（老连接不断、新连接拿新 SHA-256 指纹）...")
    c7_old = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
    assert c7_old.connect() == 101
    c7_old.login_and_ready("s7_old_user", 1)
    c7_old.ping()
    old_fp = c7_old.peer_cert_sha256
    run_ctl(ctl_env, ctl_sh, "ssl-set", "main", cfg["cert2_crt"], cfg["cert2_key"], f"{sni},*.wild.test")
    run_ctl(ctl_env, ctl_sh, "gate-remove", app_name, area_id, "gate_2", gate2_addr)
    run_ctl(ctl_env, ctl_sh, "gate-add", app_name, area_id, "gate_2", gate2_addr)
    assert_live1_mode()
    c7_old.ping()
    c_new_tls = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
    assert c_new_tls.connect() == 101
    assert c_new_tls.peer_cert_sha256 != old_fp, "热更证书后新连接指纹未变化"
    assert c_new_tls.peer_cert_sha256 == cfg["cert2_sha256"]
    c_new_tls.close()
    c_wild = WssGameClient("127.0.0.1", ap2_port, ws_path, sni="probe.wild.test", cafile=cafile)
    assert c_wild.connect() == 101
    assert c_wild.peer_cert_sha256 == cfg["cert2_sha256"]
    c_wild.close()
    print(f"  OK: 老连接不断，双 APISIX 新连接均切至新指纹 {cfg['cert2_sha256'][:23]}...")

    # === 场景 8：双 APISIX 灰度分发、真实 APISIX 拒绝非法权重 → 回滚复验并熔断第 2 台，未收敛阻止后续变更 ===
    print("[Scenario 8] 真实 APISIX 局部配置被拒 → 自动回滚复验并熔断第 2 台，未收敛阻止后续变更...")
    sys.path.insert(0, str(Path(ctl_sh).resolve().parent))
    import apisix_ctl

    home_p = Path(cfg["ingress_home"])
    good_doc, good_prom, good_rev = apisix_ctl.build_apisix_artifacts(home_p)
    bad_doc = json.loads(json.dumps(good_doc))
    bad_rev = "baddeadbeef00001"
    bad_doc["upstreams"].append(
        {
            "id": "up-bad-area-99",
            "type": "least_conn",
            "scheme": "http",
            "nodes": {gate1_addr: -1},
        }
    )
    bad_doc["routes"][-1]["plugins"]["mocking"]["response_example"] = json.dumps({"rev": bad_rev})

    os.environ["INGRESS_HOME"] = cfg["ingress_home"]
    os.environ["INGRESS_SSL_CAFILE"] = cafile
    os.environ["INGRESS_PROBE_TIMEOUT_SEC"] = "3.0"
    os.environ["INGRESS_POST_REV_SETTLE_SEC"] = "1.0"
    caught = False
    try:
        apisix_ctl.deploy_to_all_hosts(home_p, bad_doc, good_prom, bad_rev)
    except apisix_ctl.CtlError as exc:
        caught = True
        assert "apisix-1" in str(exc)
    assert caught, "期望 deploy_to_all_hosts 捕获真实 APISIX 拒绝 weight=-1 并中止"
    assert_live1_mode()
    st_r1, body_r1 = docker_exec_http(ap1_c, 9080, "/_ingress/rev")
    st_r2, body_r2 = docker_exec_http(ap2_c, 9080, "/_ingress/rev")
    assert st_r1 == 200 and json.loads(body_r1)["rev"] == good_rev
    assert st_r2 == 200 and json.loads(body_r2)["rev"] == good_rev
    run_ctl(ctl_env, ctl_sh, "gate-add", app_name, area_id, "gate_1", gate1_addr, expect_ok=False)
    run_ctl(ctl_env, ctl_sh, "gate-add", "other_app", "3", "gate_1", "10.99.0.1:19101", expect_ok=False)
    run_ctl(ctl_env, ctl_sh, "apply")
    run_ctl(ctl_env, ctl_sh, "status")
    print("  OK: 真实 APISIX 拒绝非法权重被 Control API 捕获，自动回滚复验并保持受限权限，apply 收敛恢复")

    # === 场景 9：运行中写坏 apisix.json 不断老连接 + 带着损坏 JSON 重启 APISIX 拦截退出 ===
    print("[Scenario 9] 运行中写坏 apisix.json 不断线，重启损坏配置拦截退出...")
    live1_json = Path(cfg["live1_dir"]) / "apisix.json"
    time.sleep(1.1)
    tmp_bad = Path(cfg["live1_dir"]) / ".corrupt.tmp"
    tmp_bad.write_text("{corrupt json !!!", encoding="utf-8")
    os.chmod(tmp_bad, expected_mode)
    os.replace(tmp_bad, live1_json)
    time.sleep(2.0)
    c7_old.ping()
    c_still_ok = WssGameClient("127.0.0.1", ap1_port, ws_path, sni=sni, cafile=cafile)
    assert c_still_ok.connect() == 101
    c_still_ok.close()
    c7_old.close()

    bad_restart = subprocess.run(
        [
            "docker", "run", "--rm", "--group-add", cfg["apisix_group_add"],
            "--entrypoint", "/bin/sh",
            "-v", f"{cfg['config_yaml']}:/usr/local/apisix/conf/config.yaml:ro",
            "-v", f"{cfg['entrypoint_sh']}:/opt/apisix-entrypoint.sh:ro",
            "-v", f"{cfg['live1_dir']}:/opt/apisix-live:ro",
            cfg["apisix_image"], "/opt/apisix-entrypoint.sh",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert bad_restart.returncode != 0, "带着损坏 apisix.json 重启 APISIX 必须启动失败"
    run_ctl(ctl_env, ctl_sh, "apply")
    assert_live1_mode()
    print("  OK: 运行中损坏配置不中断流量，重启损坏配置被 entrypoint.sh 拦截退出")

    # === 场景 10：文件模式 9091 指标可抓、ssl_metrics.prom 缺失返 502、9180 未监听 ===
    print("[Scenario 10] 9091 合并指标、ssl_metrics.prom 缺失返 502 与 9180 未监听核验...")
    st_m, body_m = docker_exec_http(ap1_c, 9091, "/apisix/prometheus/metrics")
    assert st_m == 200
    assert "apisix_nginx_http_current_connections" in body_m
    assert f'ingress_ssl_cert_expiry_timestamp_seconds{{ssl_id="main",sni="{sni}"}}' in body_m

    prom1 = Path(cfg["live1_dir"]) / "ssl_metrics.prom"
    prom1_bak = prom1.read_text(encoding="utf-8")
    prom1.unlink()
    st_m502, _ = docker_exec_http(ap1_c, 9091, "/apisix/prometheus/metrics")
    assert st_m502 == 502, f"ssl_metrics.prom 缺失时 9091 应返 502，实际 {st_m502}"
    prom1.write_text(prom1_bak, encoding="utf-8")
    os.chmod(prom1, 0o644)
    st_m_rec, _ = docker_exec_http(ap1_c, 9091, "/apisix/prometheus/metrics")
    assert st_m_rec == 200

    p9180 = subprocess.run(
        ["docker", "exec", ap1_c, "/bin/bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/9180"],
        capture_output=True,
        check=False,
    )
    assert p9180.returncode != 0, "Standalone 文件模式不应监听 9180 Admin API"
    print("  OK: 9091 合并指标正常、缺失返 502、9180 未监听")

    # === 场景 11：末节点移除删除大区路由并允许地址复用 ===
    print("[Scenario 11] 末节点移除清空大区路由 + 恢复合法空名单 + 释放地址可复用...")
    run_ctl(ctl_env, ctl_sh, "gate-remove", app_name, area_id, "gate_2", gate2_addr)
    run_ctl(ctl_env, ctl_sh, "gate-remove", app_name, area_id, "gate_1", gate1_addr)
    for ap_p in (ap1_port, ap2_port):
        c_gone = WssGameClient("127.0.0.1", ap_p, ws_path, sni=sni, cafile=cafile)
        assert c_gone.connect() == 404, "移除最后一台 Gate 后大区路由必须返回 404"
    run_ctl(ctl_env, ctl_sh, "status")
    run_ctl(ctl_env, ctl_sh, "gate-add", "reuse_last", "2", "gate", gate1_addr)
    run_ctl(ctl_env, ctl_sh, "gate-remove", "reuse_last", "2", "gate", gate1_addr)
    run_ctl(ctl_env, ctl_sh, "status")
    print("  OK: 末节点移除与地址复用通过")
    print("APISIX 接入层真实端到端全部场景验收通过！")


if __name__ == "__main__":
    main()
