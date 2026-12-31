#!/usr/bin/env python3
"""APISIX 3.21.0 Standalone JSON 统一运维工具（零第三方依赖，仅依赖 python3 与 openssl）。

设计边界：
- 每个环境只有一套固定版本的公共控制工具和一个显式指定的 `INGRESS_HOME`（禁止回落到当前仓库 `.local`）；
- 期望配置真源：`<INGRESS_HOME>/state/routes.json`（version 2，按大区记录 `node -> addr` 映射）与 `<INGRESS_HOME>/certs/<ssl_id>/`；
- 运行期产物：`<INGRESS_HOME>/live/apisix.json`（含私钥，严格 0600/0640 无 0644 兜底，严禁进 git）与 `ssl_metrics.prom`；
- 首次建环境用 `render --init` 创建空名单并渲染初始文件；其余所有命令严格读取 `routes.json`，缺失/损坏/旧版一律失败；
- 单机并发保护：先确定 `INGRESS_HOME`，再持有 `<INGRESS_HOME>/state/.ctl.lock` 非阻塞排他锁；
- 逐台灰度分发：先在内存合成候选配置并检查 `hosts.list` → 写 `deploy.state` 标记待发布 → 原子写名单 → 逐台分发核验（`mtime+1s`、
  `/_ingress/rev`、Control API `/v1/routes` & `/v1/upstreams`、`openssl s_client` 证书链与叶子 SHA-256 指纹）→ 全体通过才清标记；
- 熔断与恢复：任一台失败立即回滚并复验上一份配置，熔断停止后续分发；未收敛期间禁止叠加新变更（含无变化命令），
  仅允许 `status` 与修复后执行 `apply` 收敛。
"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import copy
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import time
from typing import Any, Iterator

ROUTES_VERSION = 2
INFRA_REPO_ROOT = Path(__file__).resolve().parents[1]
GAME_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}$")
AREA_ID_RE = re.compile(r"^[1-9][0-9]*$")
GATE_NODE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
RESERVED_GAME_NODE_RE = re.compile(r"^game(?:_[1-9][0-9]*)?$")
IPV4_PORT_RE = re.compile(r"^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3}):([1-9][0-9]{0,4})$")
SSL_ID_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}$")
SNI_RE = re.compile(r"^(\*\.)?[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$")
CERT_PEM_RE = re.compile(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", re.DOTALL)

DEFAULT_PROBE_TIMEOUT_SEC = 6.0
DEFAULT_POST_REV_SETTLE_SEC = 1.0


class CtlError(RuntimeError):
    """运维脚本业务或校验失败异常。"""


@dataclass(frozen=True)
class HostTarget:
    kind: str  # "local" | "ssh"
    name: str
    live_dir: str
    container: str
    tls_addr: str
    ssh_host: str = ""
    ssh_port: int = 22


@dataclass(frozen=True)
class CertInfo:
    leaf_sha256: str
    not_before: int
    not_after: int
    san_dns: tuple[str, ...]


@dataclass(frozen=True)
class ExpectedSpec:
    rev: str
    routes: dict[str, dict[str, Any]]
    upstreams: dict[str, dict[str, int]]
    ssls: tuple[tuple[str, tuple[str, ...], str], ...]  # (ssl_id, snis, leaf_sha256)


def reject_repo_path(path: Path, label: str) -> Path:
    """拒绝将含私钥或运行状态的接入目录写入程序仓库目录内，防止误提交进 Git。"""
    resolved = path.resolve()
    if resolved == INFRA_REPO_ROOT or INFRA_REPO_ROOT in resolved.parents:
        raise CtlError(
            f"{label} 禁止指向程序仓库目录内（防止私钥误提交进 Git）: {resolved}（仓库根目录: {INFRA_REPO_ROOT}）"
        )
    return resolved


def resolve_ingress_home() -> Path:
    env_home = os.environ.get("INGRESS_HOME", "").strip()
    if not env_home:
        raise CtlError(
            "必须显式设置环境变量 INGRESS_HOME（指向本环境唯一公共接入目录），禁止回落到当前仓库 .local"
        )
    p = Path(env_home)
    if not p.is_absolute():
        raise CtlError(
            f"INGRESS_HOME 必须为绝对路径（避免与 --project-dir 相对路径解析不一致）: {env_home}"
        )
    return reject_repo_path(p, "INGRESS_HOME")


def state_dir(home: Path) -> Path:
    return reject_repo_path(home / "state", "state 目录")


def certs_dir(home: Path) -> Path:
    return reject_repo_path(home / "certs", "certs 目录")


def live_dir(home: Path) -> Path:
    return reject_repo_path(home / "live", "live 目录")


def routes_file(home: Path) -> Path:
    return state_dir(home) / "routes.json"


def hosts_file(home: Path) -> Path:
    return state_dir(home) / "hosts.list"


def deploy_state_file(home: Path) -> Path:
    return state_dir(home) / "deploy.state"


def lock_file(home: Path) -> Path:
    return state_dir(home) / ".ctl.lock"


@contextmanager
def acquire_ctl_lock(home: Path) -> Iterator[None]:
    """全命令周期持有的本机非阻塞排他文件锁，防止同一运维机并发改配置或交叉分发。"""
    sdir = state_dir(home)
    sdir.mkdir(parents=True, exist_ok=True)
    lpath = lock_file(home)
    fd = os.open(str(lpath), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise CtlError(f"已有另一个 apisix-ctl 进程正在运行（锁文件: {lpath}），请等待其完成后再执行") from exc
        os.ftruncate(fd, 0)
        os.write(fd, f"pid={os.getpid()} ts={int(time.time())}\n".encode("utf-8"))
        yield
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def _parse_int_id(raw: str, label: str) -> int:
    if not re.match(r"^[0-9]+$", raw):
        raise CtlError(f"非法 {label}: {raw!r}（必须为非负整数）")
    return int(raw)


def validate_perm_policy_for_runtime(
    *,
    platform_name: str,
    euid: int | None,
    user_gids: set[int],
    owner_spec: str,
    group_spec: str,
    apisix_group_add: str,
) -> tuple[int, int, int]:
    """静态核对私钥文件权限策略与当前执行身份/容器 gid 的兼容性（零磁盘副作用）。"""
    owner_s = owner_spec.strip()
    group_s = group_spec.strip()
    gadd_s = apisix_group_add.strip() or "636"
    gadd_gid = _parse_int_id(gadd_s, "APISIX_GROUP_ADD")

    if owner_s:
        uid_s, sep, gid_s = owner_s.partition(":")
        uid = _parse_int_id(uid_s, "INGRESS_FILE_OWNER uid")
        gid = _parse_int_id(gid_s, "INGRESS_FILE_OWNER gid") if sep and gid_s else uid
        if euid not in (None, 0) and uid != euid:
            raise CtlError(
                f"当前非 root 执行用户（uid={euid}）无法将 apisix.json 属主改为 INGRESS_FILE_OWNER={owner_s}；"
                "请使用具备相应权限的维护账号，或改用当前用户所属受限组（INGRESS_FILE_GROUP + APISIX_GROUP_ADD + 0640）"
            )
        if euid not in (None, 0) and gid not in user_gids:
            raise CtlError(
                f"当前非 root 执行用户（uid={euid}）不属于组 gid={gid}，无法设置 INGRESS_FILE_OWNER={owner_s}"
            )
        if platform_name.startswith("linux") and uid != 636:
            raise CtlError(
                f"Linux 下 INGRESS_FILE_OWNER={owner_s} 生成的 0600 文件对容器 uid 636 不可读，"
                "请指定 636:636 或改用受限组与 0640"
            )
        return uid, gid, 0o600

    if group_s:
        gid = _parse_int_id(group_s, "INGRESS_FILE_GROUP")
        if platform_name == "darwin" and gid == 20:
            raise CtlError(
                "macOS 不应将通用主组 staff(20) 当作私钥专属组；"
                "macOS 开发请留空 INGRESS_FILE_OWNER 与 INGRESS_FILE_GROUP（使用 0600），或使用专用受限组"
            )
        if euid not in (None, 0) and gid not in user_gids:
            raise CtlError(
                f"当前非 root 执行用户（uid={euid}）不属于组 INGRESS_FILE_GROUP={gid}，无法设置 0640 属组"
            )
        if platform_name.startswith("linux") and gid != 636 and gadd_gid != gid:
            raise CtlError(
                f"Linux 下设置 INGRESS_FILE_GROUP={gid}（0640）时必须同步设置 APISIX_GROUP_ADD={gid}，"
                f"否则容器 uid 636 无法读取私钥文件（当前 APISIX_GROUP_ADD={gadd_gid}）"
            )
        return -1, gid, 0o640

    # 均未设置 -> 0600（仅当前属主可读）
    if platform_name.startswith("linux") and euid != 636:
        raise CtlError(
            f"Linux 下未设置 INGRESS_FILE_OWNER 或 INGRESS_FILE_GROUP 时，apisix.json 将以 0600 归属当前 uid={euid}，"
            "容器 uid 636 无法读取；请以 root 维护账号配置 INGRESS_FILE_OWNER=636:636（0600），"
            "或配置当前用户所属受限组 INGRESS_FILE_GROUP=<gid> + APISIX_GROUP_ADD=<gid>（0640）"
        )
    return -1, -1, 0o600


def cmd_check_perms(home: Path) -> None:
    """只读静态预检 INGRESS_HOME 父目录可写性与私钥文件权限策略（绝不创建目录、文件或锁文件）。"""
    if home.exists():
        if not home.is_dir():
            raise CtlError(f"INGRESS_HOME 存在但不是目录: {home}")
        if not os.access(home, os.W_OK | os.X_OK):
            raise CtlError(f"INGRESS_HOME 不可写: {home}")
    else:
        parent = home.parent
        if not parent.is_dir():
            raise CtlError(f"INGRESS_HOME 父目录不存在: {parent}（请运维先创建父目录）")
        if not os.access(parent, os.W_OK | os.X_OK):
            raise CtlError(f"INGRESS_HOME 父目录不可写: {parent}")

    _, _, mode, _, _ = resolve_secret_perm_policy()
    print(f"权限预检通过: INGRESS_HOME={home} json_mode={oct(mode)}")


def resolve_secret_perm_policy(*, remote: bool = False) -> tuple[int, int, int, str, str]:
    """预检、发布、备份和回滚共用权限规则。远端执行账号的 chown 权限由 SSH 目标机检查。"""
    owner = os.environ.get("INGRESS_FILE_OWNER", "").strip()
    group = os.environ.get("INGRESS_FILE_GROUP", "").strip()
    if remote and not (owner or group):
        raise CtlError("SSH 发布须显式配置 INGRESS_FILE_OWNER 或 INGRESS_FILE_GROUP")
    uid, gid, mode = validate_perm_policy_for_runtime(
        platform_name="linux" if remote else sys.platform,
        euid=None if remote else os.geteuid(),
        user_gids=set(os.getgroups()) | {os.getegid()},
        owner_spec=owner,
        group_spec=group,
        apisix_group_add=os.environ.get("APISIX_GROUP_ADD", "636"),
    )
    return uid, gid, mode, f"{uid}:{gid}" if uid != -1 else "", str(gid) if mode == 0o640 else ""


def atomic_write_text(
    path: Path,
    content: str,
    mode: int | None = None,
    *,
    uid: int = -1,
    gid: int = -1,
    min_mtime_gt: int | None = None,
) -> None:
    """使用 tempfile.mkstemp（初始即 0600）原子写入文件，避免短暂全员可读窗口。"""
    reject_repo_path(path.parent, "目标目录")
    reject_repo_path(path, "目标文件")
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(content)
            fh.flush()
            os.fsync(fh.fileno())
        if uid != -1 or gid != -1:
            try:
                os.chown(tmp_path, uid, gid)
            except OSError as exc:
                raise CtlError(
                    f"设置 {path} 属主/属组（uid={uid}, gid={gid}）失败: {exc}。"
                    "请使用有相应权限的维护账号，或改用当前执行者可设置的受限属组（INGRESS_FILE_GROUP + APISIX_GROUP_ADD）"
                ) from exc
        if mode is not None:
            os.chmod(tmp_path, mode)
        if min_mtime_gt is not None:
            cur_m = int(tmp_path.stat().st_mtime)
            if cur_m <= min_mtime_gt:
                wait = (min_mtime_gt + 1.05) - time.time()
                if wait > 0:
                    time.sleep(wait)
                os.utime(tmp_path, None)
        os.replace(tmp_path, path)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def validate_game(game: str) -> str:
    if not GAME_RE.match(game):
        raise CtlError(
            f"非法 game 名称: {game!r}（严格遵循 APP_NAME 规则：1~32 位小写字母/数字/下划线且以小写字母开头，禁止 '-'）"
        )
    return game


def validate_area_id(raw: str) -> int:
    if not AREA_ID_RE.match(raw):
        raise CtlError(f"非法 area_id: {raw!r}（必须为无前导零正整数）")
    return int(raw)


def validate_gate_node_name(node: str) -> str:
    if not GATE_NODE_RE.match(node) or node.startswith("__"):
        raise CtlError(
            f"非法 gate 节点名: {node!r}（允许字母/数字开头、1~64 位 [A-Za-z0-9_.-]，不含空白/'|' 且不以 '__' 开头）"
        )
    if node == "center" or RESERVED_GAME_NODE_RE.match(node):
        raise CtlError(f"gate 节点名禁止使用保留名 game/game_<N> 或 center: {node!r}")
    return node


def validate_upstream_addr(addr: str) -> str:
    """校验 APISIX 上游地址：仅允许接入机可达的私网字面 IPv4（10/8、172.16-31/12、192.168/16，无前导零）+ 合法端口。"""
    raw = addr.strip()
    m = IPV4_PORT_RE.match(raw)
    if not m:
        raise CtlError(
            f"非法 APISIX 上游地址: {addr!r}（必须为无前导零私网字面 IPv4:port，拒绝域名、IPv6、端口 0 或前导零）"
        )
    octets_s = m.groups()[:4]
    port_s = m.group(5)
    octets: list[int] = []
    for seg in octets_s:
        if len(seg) > 1 and seg.startswith("0"):
            raise CtlError(f"非法 APISIX 上游地址（IPv4 段落禁止前导零）: {addr!r}")
        v = int(seg)
        if v < 0 or v > 255:
            raise CtlError(f"非法 APISIX 上游地址（IPv4 段落越界）: {addr!r}")
        octets.append(v)
    n1, n2 = octets[0], octets[1]
    if n1 == 127:
        raise CtlError(
            f"APISIX 上游地址禁止使用回环地址 {addr!r}（APISIX 位于独立容器内，127.0.0.1 指向容器自身；请填写接入机可达的私网 IPv4）"
        )
    if octets == [0, 0, 0, 0]:
        raise CtlError(f"禁止将 0.0.0.0 写入 APISIX Upstream 节点: {addr!r}")
    is_private = (n1 == 10) or (n1 == 172 and 16 <= n2 <= 31) or (n1 == 192 and n2 == 168)
    if not is_private:
        raise CtlError(
            f"APISIX 上游地址仅允许私网字面 IPv4（10/8、172.16-31/12、192.168/16），拒绝公网或非常规地址: {addr!r}"
        )
    port = int(port_s)
    if port < 1 or port > 65535:
        raise CtlError(f"非法端口号: {addr!r}")
    return f"{octets[0]}.{octets[1]}.{octets[2]}.{octets[3]}:{port}"


def validate_areas_map(raw_areas: Any, source_label: str) -> dict[str, dict[str, Any]]:
    """严格校验 version 2 areas 结构与全局地址唯一性。"""
    if not isinstance(raw_areas, dict):
        raise CtlError(f"{source_label} 格式非法，areas 必须为 JSON 对象")
    areas: dict[str, dict[str, Any]] = {}
    seen_addrs: dict[str, str] = {}
    for key, val in raw_areas.items():
        if not isinstance(val, dict):
            raise CtlError(f"{source_label} 条目 {key!r} 非法")
        game = validate_game(str(val.get("game", "")))
        area_id = validate_area_id(str(val.get("area_id", "")))
        expected_key = f"{game}/area_{area_id}"
        if str(key) != expected_key:
            raise CtlError(f"{source_label} 条目键 {key!r} 与内容 {expected_key!r} 不一致")
        raw_gates = val.get("gates")
        if not isinstance(raw_gates, dict) or not raw_gates:
            raise CtlError(f"{source_label} 条目 {key!r} 的 gates 必须为非空 node->addr 对象映射")
        norm_gates: dict[str, str] = {}
        for node_k, addr_v in raw_gates.items():
            node = validate_gate_node_name(str(node_k))
            if not isinstance(addr_v, str):
                raise CtlError(f"{source_label} 条目 {key!r} 节点 {node!r} 的地址必须为字符串")
            addr = validate_upstream_addr(addr_v)
            owner_tag = f"{expected_key}/{node}"
            if addr in seen_addrs:
                raise CtlError(
                    f"{source_label} 地址冲突: {addr} 同时归属 {seen_addrs[addr]} 与 {owner_tag}"
                )
            seen_addrs[addr] = owner_tag
            norm_gates[node] = addr
        areas[expected_key] = {
            "game": game,
            "area_id": area_id,
            "gates": {n: norm_gates[n] for n in sorted(norm_gates.keys())},
        }
    return areas


def load_routes_state(home: Path) -> dict[str, dict[str, Any]]:
    """严格读取 routes.json：缺失、不可读、损坏、版本不符或旧版数组均直接失败，绝不推断为空。"""
    rfile = routes_file(home)
    if not rfile.is_file():
        raise CtlError(
            f"路由清单缺失: {rfile}（禁止推断为空；首次建环境请执行 `apisix-ctl.sh render --init`，已有部署丢失名单请从备份恢复）"
        )
    try:
        data = json.loads(rfile.read_text(encoding="utf-8"))
    except Exception as exc:
        raise CtlError(f"读取路由清单 {rfile} 失败: {exc}") from exc
    if not isinstance(data, dict):
        raise CtlError(f"路由清单 {rfile} 格式非法，必须为 JSON 对象")
    version = data.get("version")
    if version != ROUTES_VERSION:
        raise CtlError(
            f"路由清单 {rfile} 版本不符（当前={version!r}，要求 version={ROUTES_VERSION}）"
        )
    return validate_areas_map(data.get("areas"), f"路由清单 {rfile}")


def save_routes_state(home: Path, areas: dict[str, dict[str, Any]]) -> None:
    payload = {"version": ROUTES_VERSION, "areas": {k: areas[k] for k in sorted(areas.keys())}}
    atomic_write_text(routes_file(home), json.dumps(payload, indent=2, ensure_ascii=False, sort_keys=True) + "\n", 0o644)


def load_deploy_state(home: Path) -> dict[str, Any] | None:
    p = deploy_state_file(home)
    if not p.is_file():
        return None
    try:
        data = json.loads(p.read_text(encoding="utf-8"))
    except Exception as exc:
        raise CtlError(f"读取未收敛发布状态 {p} 失败: {exc}") from exc
    if not isinstance(data, dict):
        raise CtlError(f"未收敛发布状态 {p} 格式非法")
    return data


def save_deploy_state(home: Path, state: dict[str, Any]) -> None:
    atomic_write_text(
        deploy_state_file(home),
        json.dumps(state, indent=2, ensure_ascii=False, sort_keys=True) + "\n",
        0o644,
    )


def clear_deploy_state(home: Path) -> None:
    deploy_state_file(home).unlink(missing_ok=True)


def require_converged(home: Path) -> None:
    pending = load_deploy_state(home)
    if pending is not None:
        raise CtlError(
            f"检测到上次发布（target_rev={pending.get('target_rev')}）尚未全量收敛，"
            "禁止叠加新变更！请先执行 `apisix-ctl.sh status` 核查异常接入机，修复后执行 `apisix-ctl.sh apply` 收敛。"
        )


def validate_ssl_id(ssl_id: str) -> str:
    if not SSL_ID_RE.match(ssl_id):
        raise CtlError(f"非法 ssl_id: {ssl_id!r}（仅允许字母/数字开头，1~64 位 [A-Za-z0-9_.-]）")
    return ssl_id


def parse_sni_list(raw: str) -> list[str]:
    items = [x.strip().lower() for x in raw.split(",") if x.strip()]
    if not items:
        raise CtlError("SNI 列表不能为空")
    out: list[str] = []
    seen: set[str] = set()
    for sni in items:
        if not SNI_RE.match(sni):
            raise CtlError(f"非法 SNI 域名: {sni!r}")
        if sni not in seen:
            seen.add(sni)
            out.append(sni)
    return sorted(out)


def parse_openssl_gmt_time(raw: str) -> int:
    s = " ".join(raw.strip().split())
    try:
        dt = datetime.strptime(s, "%b %d %H:%M:%S %Y %Z").replace(tzinfo=timezone.utc)
    except ValueError as exc:
        raise CtlError(f"无法解析证书时间字段: {raw!r}") from exc
    return int(dt.timestamp())


def inspect_cert_pem(cert_pem: str) -> CertInfo:
    proc = subprocess.run(
        ["openssl", "x509", "-noout", "-text", "-fingerprint", "-sha256", "-dates"],
        input=cert_pem.encode("utf-8"),
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        raise CtlError(f"解析证书失败: {proc.stderr.decode('utf-8', errors='replace').strip()}")
    out = proc.stdout.decode("utf-8", errors="replace")
    lines = out.splitlines()

    leaf_sha256 = ""
    not_before: int | None = None
    not_after: int | None = None
    san_dns: list[str] = []

    for idx, line in enumerate(lines):
        stripped = line.strip()
        if "Fingerprint=" in stripped and stripped.lower().startswith("sha256"):
            leaf_sha256 = stripped.split("=", 1)[1].strip().upper()
        elif stripped.startswith("notBefore="):
            not_before = parse_openssl_gmt_time(stripped.split("=", 1)[1])
        elif stripped.startswith("notAfter="):
            not_after = parse_openssl_gmt_time(stripped.split("=", 1)[1])
        elif "X509v3 Subject Alternative Name:" in stripped:
            if idx + 1 < len(lines):
                for entry in lines[idx + 1].split(","):
                    e = entry.strip()
                    if e.startswith("DNS:"):
                        san_dns.append(e[4:].strip().lower())

    if not leaf_sha256 or not_before is None or not_after is None:
        raise CtlError("证书缺少 SHA-256 指纹或有效期字段")
    return CertInfo(
        leaf_sha256=leaf_sha256,
        not_before=not_before,
        not_after=not_after,
        san_dns=tuple(sorted(set(san_dns))),
    )


def verify_cert_and_key(cert_pem: str, key_pem: str, snis: list[str], now_ts: int | None = None) -> CertInfo:
    """严格校验证书与私钥：公钥匹配（RSA/ECDSA 通用）、已生效且未过期、SAN 覆盖全部目标 SNI（禁 CN 兜底）。"""
    info = inspect_cert_pem(cert_pem)

    p_cert = subprocess.run(
        ["openssl", "x509", "-pubkey", "-noout"],
        input=cert_pem.encode("utf-8"),
        capture_output=True,
        check=False,
    )
    if p_cert.returncode != 0:
        raise CtlError(f"提取证书公钥失败: {p_cert.stderr.decode('utf-8', errors='replace').strip()}")

    p_key = subprocess.run(
        ["openssl", "pkey", "-pubout"],
        input=key_pem.encode("utf-8"),
        capture_output=True,
        check=False,
    )
    if p_key.returncode != 0:
        raise CtlError(f"解析私钥失败: {p_key.stderr.decode('utf-8', errors='replace').strip()}")

    if p_cert.stdout.strip() != p_key.stdout.strip():
        raise CtlError("证书与私钥公钥不匹配（拒绝导入）")

    now = int(time.time()) if now_ts is None else now_ts
    if now < info.not_before:
        raise CtlError(f"证书尚未进入有效期（notBefore={info.not_before}, now={now}）")
    if now >= info.not_after:
        raise CtlError(f"证书已过期（notAfter={info.not_after}, now={now}）")

    if not info.san_dns:
        raise CtlError("证书缺少 X509v3 Subject Alternative Name (DNS SAN)，禁止仅凭 CN 兜底")

    for sni in snis:
        if not san_covers_sni(info.san_dns, sni):
            raise CtlError(f"证书 SAN {list(info.san_dns)} 未覆盖目标 SNI {sni!r}")

    return info


def san_covers_sni(san_dns: tuple[str, ...], sni: str) -> bool:
    target = sni.lower()
    for pat in san_dns:
        if pat == target:
            return True
        if pat.startswith("*.") and not target.startswith("*."):
            suffix = pat[1:]  # ".example.com"
            if target.endswith(suffix):
                prefix = target[: -len(suffix)]
                if prefix and "." not in prefix:
                    return True
    return False


def probe_hostname_for_sni(sni: str) -> str:
    if sni.startswith("*."):
        return "probe." + sni[2:]
    return sni


def load_all_certs(home: Path) -> list[dict[str, Any]]:
    cdir = certs_dir(home)
    if not cdir.is_dir():
        return []
    entries: list[dict[str, Any]] = []
    for sub in sorted(cdir.iterdir()):
        if not sub.is_dir() or sub.name.startswith("."):
            continue
        reject_repo_path(sub, f"证书目录 {sub.name}")
        ssl_id = validate_ssl_id(sub.name)
        meta_path = sub / "meta.json"
        cert_path = sub / "cert.pem"
        key_path = sub / "key.pem"
        if not (meta_path.is_file() and cert_path.is_file() and key_path.is_file()):
            raise CtlError(f"证书目录 {sub} 缺少 meta.json / cert.pem / key.pem")
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        snis = parse_sni_list(",".join(meta.get("snis") or []))
        cert_pem = cert_path.read_text(encoding="utf-8")
        key_pem = key_path.read_text(encoding="utf-8")
        info = verify_cert_and_key(cert_pem, key_pem, snis)
        entries.append(
            {
                "id": ssl_id,
                "snis": snis,
                "cert": cert_pem,
                "key": key_pem,
                "leaf_sha256": info.leaf_sha256,
                "not_before": info.not_before,
                "not_after": info.not_after,
            }
        )
    return entries


def build_apisix_artifacts(
    home: Path,
    *,
    areas_override: dict[str, dict[str, Any]] | None = None,
    certs_override: list[dict[str, Any]] | None = None,
) -> tuple[dict[str, Any], str, str]:
    """根据 routes.json + certs/ 合成 (apisix_doc, ssl_metrics_prom, rev)。

    Route 精确匹配 `/g/<game>/area_<area_id>/ws` 并原样转发给 Gate（无 proxy-rewrite）。
    """
    areas = validate_areas_map(areas_override, "候选路由清单") if areas_override is not None else load_routes_state(home)
    certs = certs_override if certs_override is not None else load_all_certs(home)

    upstreams: list[dict[str, Any]] = []
    routes: list[dict[str, Any]] = []

    for area_key in sorted(areas.keys()):
        item = areas[area_key]
        game = item["game"]
        area_id = item["area_id"]
        gate_addrs = sorted(item["gates"].values())

        up_id = f"up-{game}-area-{area_id}"
        route_id = f"game-{game}-area-{area_id}"
        uri = f"/g/{game}/area_{area_id}/ws"

        upstreams.append(
            {
                "id": up_id,
                "type": "least_conn",
                "scheme": "http",
                "timeout": {"connect": 5, "send": 120, "read": 120},
                "checks": {
                    "active": {
                        "type": "tcp",
                        "concurrency": 10,
                        "timeout": 2,
                        "healthy": {"interval": 3, "successes": 2},
                        "unhealthy": {"interval": 3, "tcp_failures": 3, "timeouts": 3},
                    }
                },
                "nodes": {g: 100 for g in gate_addrs},
            }
        )
        routes.append(
            {
                "id": route_id,
                "uri": uri,
                "upstream_id": up_id,
                "enable_websocket": True,
                "plugins": {
                    "prometheus": {},
                },
            }
        )

    seen_snis: dict[str, str] = {}
    for c in certs:
        for sni in c["snis"]:
            if sni in seen_snis:
                raise CtlError(f"证书 SNI 冲突: {sni!r} 同时存在于 {seen_snis[sni]!r} 与 {c['id']!r}")
            seen_snis[sni] = c["id"]

    ssls: list[dict[str, Any]] = [
        {"id": c["id"], "cert": c["cert"], "key": c["key"], "snis": c["snis"]} for c in certs
    ]

    digest_input = json.dumps(
        {"upstreams": upstreams, "routes": routes, "ssls": ssls},
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=False,
    ).encode("utf-8")
    rev = hashlib.sha256(digest_input).hexdigest()[:16]

    routes_with_meta = list(routes) + [
        {
            "id": "_ingress_meta",
            "uri": "/_ingress/rev",
            "remote_addrs": ["127.0.0.1"],
            "plugins": {
                "mocking": {
                    "response_status": 200,
                    "response_example": json.dumps({"rev": rev}, separators=(",", ":")),
                    "content_type": "application/json",
                }
            },
        }
    ]

    doc: dict[str, Any] = {
        "upstreams": upstreams,
        "routes": routes_with_meta,
    }
    if ssls:
        doc["ssls"] = ssls

    prom_lines = [
        "# HELP ingress_ssl_cert_count Number of configured TLS certificates on APISIX ingress",
        "# TYPE ingress_ssl_cert_count gauge",
        f"ingress_ssl_cert_count {len(certs)}",
        "# HELP ingress_ssl_cert_expiry_timestamp_seconds TLS certificate notAfter Unix timestamp in seconds",
        "# TYPE ingress_ssl_cert_expiry_timestamp_seconds gauge",
    ]
    for c in certs:
        for sni in c["snis"]:
            prom_lines.append(
                f'ingress_ssl_cert_expiry_timestamp_seconds{{ssl_id="{c["id"]}",sni="{sni}"}} {c["not_after"]}'
            )
    prom_text = "\n".join(prom_lines) + "\n"
    return doc, prom_text, rev


def _format_node_addr(host: str, port: int | str) -> str:
    h = str(host).strip()
    if ":" in h and not (h.startswith("[") and h.endswith("]")):
        h = f"[{h}]"
    return f"{h}:{int(port)}"


def spec_from_apisix_doc(doc: dict[str, Any]) -> ExpectedSpec:
    """从任意一份 apisix.json（本次新配置或 .prev 备份配置）提取完整核验期望。"""
    routes_map: dict[str, dict[str, Any]] = {}
    rev = ""
    for r in doc.get("routes") or []:
        rid = str(r["id"])
        routes_map[rid] = {
            "uri": r.get("uri"),
            "upstream_id": r.get("upstream_id"),
        }
        if rid == "_ingress_meta":
            mocking = (r.get("plugins") or {}).get("mocking") or {}
            ex = mocking.get("response_example", "")
            try:
                rev = str(json.loads(ex).get("rev", ""))
            except Exception:
                rev = ""

    upstreams_map: dict[str, dict[str, int]] = {}
    for u in doc.get("upstreams") or []:
        uid = str(u["id"])
        nodes_norm: dict[str, int] = {}
        raw_nodes = u.get("nodes") or {}
        if isinstance(raw_nodes, dict):
            for k, v in raw_nodes.items():
                nodes_norm[str(k)] = int(v)
        elif isinstance(raw_nodes, list):
            for n in raw_nodes:
                nodes_norm[_format_node_addr(n["host"], n["port"])] = int(n.get("weight", 1))
        upstreams_map[uid] = nodes_norm

    ssls_list: list[tuple[str, tuple[str, ...], str]] = []
    for s in doc.get("ssls") or []:
        info = inspect_cert_pem(str(s["cert"]))
        snis = tuple(sorted(str(x).lower() for x in (s.get("snis") or [])))
        ssls_list.append((str(s["id"]), snis, info.leaf_sha256))

    if not rev:
        raise CtlError("apisix.json 缺少 _ingress_meta.rev 字段")
    return ExpectedSpec(
        rev=rev,
        routes=routes_map,
        upstreams=upstreams_map,
        ssls=tuple(ssls_list),
    )


def parse_hosts_list(home: Path) -> list[HostTarget]:
    hfile = hosts_file(home)
    if not hfile.is_file():
        raise CtlError(
            f"缺少接入机列表 {hfile}；首次初始化请使用 `render --init`，正式热发布请先配置 hosts.list"
        )
    targets: list[HostTarget] = []
    seen_names: set[str] = set()
    for lineno, raw in enumerate(hfile.read_text(encoding="utf-8").splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = shlex.split(line)
        kind = parts[0]
        if kind not in ("local", "ssh"):
            raise CtlError(f"{hfile}:{lineno}: 目标类型必须为 local 或 ssh，当前={kind!r}")
        kv: dict[str, str] = {}
        for token in parts[1:]:
            if "=" not in token:
                raise CtlError(f"{hfile}:{lineno}: 非法参数 {token!r}，格式须为 key=value")
            k, v = token.split("=", 1)
            kv[k.strip()] = v.strip()
        for req in ("name", "live", "container", "tls"):
            if not kv.get(req):
                raise CtlError(f"{hfile}:{lineno}: 缺少必填项 {req}=")
        if kind == "ssh" and not kv.get("host"):
            raise CtlError(f"{hfile}:{lineno}: ssh 目标缺少 host=<user@ip>")
        name = kv["name"]
        if name in seen_names:
            raise CtlError(f"{hfile}:{lineno}: 重复的主机名 {name!r}")
        seen_names.add(name)
        if kind == "local":
            reject_repo_path(Path(kv["live"]), f"{hfile}:{lineno} local live 目录")
        ssh_port = int(kv.get("port", "22"))
        targets.append(
            HostTarget(
                kind=kind,
                name=name,
                live_dir=kv["live"],
                container=kv["container"],
                tls_addr=kv["tls"],
                ssh_host=kv.get("host", ""),
                ssh_port=ssh_port,
            )
        )
    if not targets:
        raise CtlError(f"{hfile} 中未定义任何接入机目标")
    return targets


def publish_targets(home: Path) -> list[HostTarget]:
    """在修改名单、证书或发布标记前检查所有目标的权限配置。"""
    targets = parse_hosts_list(home)
    for kind in {target.kind for target in targets}:
        resolve_secret_perm_policy(remote=kind == "ssh")
    return targets


def _sleep_for_next_mtime(existing_path: Path) -> int | None:
    """保证新文件整数秒 mtime 严格大于旧文件（解决 APISIX 按秒级 mtime 轮询、同秒连写不重载问题）。"""
    if not existing_path.exists():
        return None
    old_mtime = int(existing_path.stat().st_mtime)
    now = time.time()
    if int(now) <= old_mtime:
        wait = (old_mtime + 1.05) - now
        if wait > 0:
            time.sleep(wait)
    return old_mtime


def write_live_dir_local(out_dir: Path, doc_json: str, prom_text: str, save_prev: bool) -> ExpectedSpec | None:
    """原子写出本地 live/apisix.json（0600/0640 无 0644 兜底）与 ssl_metrics.prom（0644），含受限 .prev 备份。"""
    out_dir = reject_repo_path(out_dir, "本地 live 输出目录")
    uid, gid, json_mode, _owner_spec, _group_spec = resolve_secret_perm_policy()
    out_dir.mkdir(parents=True, exist_ok=True)
    target_json = out_dir / "apisix.json"
    target_prom = out_dir / "ssl_metrics.prom"
    prev_json = out_dir / "apisix.json.prev"
    prev_prom = out_dir / "ssl_metrics.prom.prev"

    prev_spec: ExpectedSpec | None = None
    if save_prev and target_json.is_file():
        prev_json_text = target_json.read_text(encoding="utf-8")
        try:
            prev_spec = spec_from_apisix_doc(json.loads(prev_json_text))
        except Exception:
            prev_spec = None
        atomic_write_text(prev_json, prev_json_text, json_mode, uid=uid, gid=gid)
        if target_prom.is_file():
            atomic_write_text(prev_prom, target_prom.read_text(encoding="utf-8"), 0o644, uid=uid, gid=gid)

    old_mtime = _sleep_for_next_mtime(target_json)
    atomic_write_text(target_prom, prom_text, 0o644, uid=uid, gid=gid)
    atomic_write_text(target_json, doc_json, json_mode, uid=uid, gid=gid, min_mtime_gt=old_mtime)
    return prev_spec


def rollback_live_dir_local(out_dir: Path) -> ExpectedSpec:
    prev_json = out_dir / "apisix.json.prev"
    prev_prom = out_dir / "ssl_metrics.prom.prev"
    if not prev_json.is_file() or not prev_prom.is_file():
        raise CtlError(f"{out_dir} 缺少 apisix.json.prev 或 ssl_metrics.prom.prev，无法自动回滚")
    prev_text = prev_json.read_text(encoding="utf-8")
    prev_prom_text = prev_prom.read_text(encoding="utf-8")
    prev_spec = spec_from_apisix_doc(json.loads(prev_text))
    write_live_dir_local(out_dir, prev_text, prev_prom_text, save_prev=False)
    return prev_spec


def _ssh_base_cmd(target: HostTarget) -> list[str]:
    return [
        "ssh",
        "-p",
        str(target.ssh_port),
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=8",
        target.ssh_host,
    ]


def _ssh_write_file(target: HostTarget, remote_path: str, content: str, *, secret: bool) -> None:
    """经 ssh stdin + umask 077 写入远端临时文件，确保含私钥文件自创建起即 0600，无短暂全员可读窗口。"""
    q_path = shlex.quote(remote_path)
    q_dir = shlex.quote(str(Path(remote_path).parent))
    umask_prefix = "umask 077; " if secret else "umask 022; "
    cmd = _ssh_base_cmd(target) + [f"{umask_prefix}mkdir -p {q_dir} && cat > {q_path}"]
    proc = subprocess.run(cmd, input=content.encode("utf-8"), capture_output=True, check=False)
    if proc.returncode != 0:
        raise CtlError(f"远端写入 {target.name}:{remote_path} 失败: {proc.stderr.decode('utf-8', errors='replace').strip()}")


def _remote_perm_cmd(json_path_q: str, prom_path_q: str, owner_spec: str, group_spec: str) -> str:
    if owner_spec:
        q_own = shlex.quote(owner_spec)
        return f"chown {q_own} {json_path_q} {prom_path_q} && chmod 0600 {json_path_q} && chmod 0644 {prom_path_q}"
    if group_spec:
        q_grp = shlex.quote(group_spec)
        return f"chgrp {q_grp} {json_path_q} {prom_path_q} && chmod 0640 {json_path_q} && chmod 0644 {prom_path_q}"
    return f"chmod 0600 {json_path_q} && chmod 0644 {prom_path_q}"


def write_live_dir_ssh(target: HostTarget, doc_json: str, prom_text: str) -> ExpectedSpec | None:
    _uid, _gid, _json_mode, owner_spec, group_spec = resolve_secret_perm_policy(remote=True)
    prev_spec: ExpectedSpec | None = None
    get_prev = subprocess.run(
        _ssh_base_cmd(target) + [f"cat {shlex.quote(target.live_dir + '/apisix.json')} 2>/dev/null || true"],
        capture_output=True,
        check=False,
    )
    if get_prev.returncode != 0:
        raise CtlError(f"ssh 连接 {target.name} 失败: {get_prev.stderr.decode('utf-8', errors='replace').strip()}")
    if get_prev.stdout.strip():
        try:
            prev_spec = spec_from_apisix_doc(json.loads(get_prev.stdout.decode("utf-8")))
        except Exception:
            prev_spec = None

    r_tmp_json = f"{target.live_dir}/.apisix.json.{os.getpid()}.tmp"
    r_tmp_prom = f"{target.live_dir}/.ssl_metrics.prom.{os.getpid()}.tmp"
    _ssh_write_file(target, r_tmp_json, doc_json, secret=True)
    _ssh_write_file(target, r_tmp_prom, prom_text, secret=False)

    q_live = shlex.quote(target.live_dir)
    q_r_json = shlex.quote(r_tmp_json)
    q_r_prom = shlex.quote(r_tmp_prom)
    perm_cmd = _remote_perm_cmd(q_r_json, q_r_prom, owner_spec, group_spec)
    prev_perm_cmd = _remote_perm_cmd('"$tgt.prev.tmp"', '"$prom.prev.tmp"', owner_spec, group_spec)
    remote_script = f"""set -eu
umask 077
tgt={q_live}/apisix.json
prom={q_live}/ssl_metrics.prom
trap 'rm -f {q_r_json} {q_r_prom} "$tgt.prev.tmp" "$prom.prev.tmp"' EXIT
if [ -f "$tgt" ] && [ -f "$prom" ]; then
  cat "$tgt" > "$tgt.prev.tmp"
  cat "$prom" > "$prom.prev.tmp"
  {prev_perm_cmd}
  mv -f "$prom.prev.tmp" "$prom.prev"
  mv -f "$tgt.prev.tmp" "$tgt.prev"
fi
{perm_cmd}
if [ -f "$tgt" ]; then
  old_m=$(stat -c %Y "$tgt" 2>/dev/null || stat -f %m "$tgt")
  while [ "$(date +%s)" -le "$old_m" ]; do
    sleep 1
  done
fi
touch {q_r_json} {q_r_prom}
mv -f {q_r_prom} "$prom"
mv -f {q_r_json} "$tgt"
"""
    proc = subprocess.run(_ssh_base_cmd(target) + [remote_script], capture_output=True, check=False)
    if proc.returncode != 0:
        raise CtlError(f"远端原子替换 {target.name} 失败: {proc.stderr.decode('utf-8', errors='replace').strip()}")
    return prev_spec


def rollback_live_dir_ssh(target: HostTarget) -> ExpectedSpec:
    _uid, _gid, _json_mode, owner_spec, group_spec = resolve_secret_perm_policy(remote=True)
    q_live = shlex.quote(target.live_dir)
    get_prev = subprocess.run(
        _ssh_base_cmd(target) + [f"cat {q_live}/apisix.json.prev"],
        capture_output=True,
        check=False,
    )
    if get_prev.returncode != 0 or not get_prev.stdout.strip():
        raise CtlError(f"远端 {target.name} 缺少 apisix.json.prev，无法回滚")
    prev_spec = spec_from_apisix_doc(json.loads(get_prev.stdout.decode("utf-8")))
    rb_perm_cmd = _remote_perm_cmd('"$tgt.rb.tmp"', '"$prom.rb.tmp"', owner_spec, group_spec)
    remote_script = f"""set -eu
umask 077
tgt={q_live}/apisix.json
prom={q_live}/ssl_metrics.prom
trap 'rm -f "$prom.rb.tmp" "$tgt.rb.tmp"' EXIT
[ -f "$tgt.prev" ] && [ -f "$prom.prev" ]
old_m=$(stat -c %Y "$tgt" 2>/dev/null || stat -f %m "$tgt" 2>/dev/null || echo 0)
while [ "$(date +%s)" -le "$old_m" ]; do
  sleep 1
done
cat "$prom.prev" > "$prom.rb.tmp"
cat "$tgt.prev" > "$tgt.rb.tmp"
{rb_perm_cmd}
touch "$prom.rb.tmp" "$tgt.rb.tmp"
mv -f "$prom.rb.tmp" "$prom"
mv -f "$tgt.rb.tmp" "$tgt"
"""
    proc = subprocess.run(_ssh_base_cmd(target) + [remote_script], capture_output=True, check=False)
    if proc.returncode != 0:
        raise CtlError(f"远端 {target.name} 回滚失败: {proc.stderr.decode('utf-8', errors='replace').strip()}")
    return prev_spec


def _http_get_in_container(target: HostTarget, port: int, path: str) -> tuple[int, str]:
    """仅使用镜像自带 bash /dev/tcp 发起容器回环 HTTP/1.0 GET（无 curl/wget/python3 依赖）。"""
    bash_script = (
        f"exec 3<>/dev/tcp/127.0.0.1/{port} && "
        f"printf 'GET {path} HTTP/1.0\\r\\nHost: 127.0.0.1\\r\\n\\r\\n' >&3 && "
        "cat <&3"
    )
    if target.kind == "local":
        cmd = ["docker", "exec", target.container, "/bin/bash", "-c", bash_script]
    else:
        remote_cmd = f"docker exec {shlex.quote(target.container)} /bin/bash -c {shlex.quote(bash_script)}"
        cmd = _ssh_base_cmd(target) + [remote_cmd]
    proc = subprocess.run(cmd, capture_output=True, check=False, timeout=8)
    if proc.returncode != 0:
        raise CtlError(
            f"探测 {target.name} (127.0.0.1:{port}{path}) 失败: "
            f"{proc.stderr.decode('utf-8', errors='replace').strip()}"
        )
    raw = proc.stdout.decode("utf-8", errors="replace")
    sep = "\r\n\r\n" if "\r\n\r\n" in raw else "\n\n"
    if sep not in raw:
        raise CtlError(f"探测 {target.name} ({port}{path}) 返回非 HTTP 响应: {raw[:120]!r}")
    head, body = raw.split(sep, 1)
    first_line = head.splitlines()[0] if head.splitlines() else ""
    parts = first_line.split()
    status = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 0
    return status, body


def probe_target_rev(target: HostTarget) -> str:
    status, body = _http_get_in_container(target, 9080, "/_ingress/rev")
    if status != 200:
        raise CtlError(f"/_ingress/rev 返回 HTTP {status}")
    obj = json.loads(body)
    return str(obj.get("rev", ""))


def probe_control_entities(target: HostTarget) -> tuple[dict[str, dict[str, Any]], dict[str, dict[str, int]]]:
    st_r, body_r = _http_get_in_container(target, 9090, "/v1/routes")
    if st_r != 200:
        raise CtlError(f"Control API /v1/routes 返回 HTTP {st_r}")
    st_u, body_u = _http_get_in_container(target, 9090, "/v1/upstreams")
    if st_u != 200:
        raise CtlError(f"Control API /v1/upstreams 返回 HTTP {st_u}")

    routes_raw = json.loads(body_r) if body_r.strip() else []
    upstreams_raw = json.loads(body_u) if body_u.strip() else []

    actual_routes: dict[str, dict[str, Any]] = {}
    for item in routes_raw:
        if not isinstance(item, dict):
            continue
        val = item.get("value") if isinstance(item.get("value"), dict) else item
        rid = str(val.get("id", ""))
        if not rid:
            continue
        actual_routes[rid] = {
            "uri": val.get("uri"),
            "upstream_id": val.get("upstream_id"),
        }

    actual_upstreams: dict[str, dict[str, int]] = {}
    for item in upstreams_raw:
        if not isinstance(item, dict):
            continue
        val = item.get("value") if isinstance(item.get("value"), dict) else item
        uid = str(val.get("id", ""))
        if not uid:
            continue
        nodes_norm: dict[str, int] = {}
        raw_nodes = val.get("nodes") or []
        if isinstance(raw_nodes, dict):
            for k, v in raw_nodes.items():
                nodes_norm[str(k)] = int(v)
        elif isinstance(raw_nodes, list):
            for n in raw_nodes:
                if isinstance(n, dict) and n.get("host") is not None and n.get("port") is not None:
                    nodes_norm[_format_node_addr(n["host"], n["port"])] = int(n.get("weight", 1))
        actual_upstreams[uid] = nodes_norm

    return actual_routes, actual_upstreams


def probe_tls_leaf_sha256(tls_addr: str, sni: str) -> str:
    probe_host = probe_hostname_for_sni(sni)
    cmd = [
        "openssl",
        "s_client",
        "-connect",
        tls_addr,
        "-servername",
        probe_host,
        "-verify_hostname",
        probe_host,
        "-verify_return_error",
    ]
    cafile = os.environ.get("INGRESS_SSL_CAFILE", "").strip()
    if cafile:
        cmd.extend(["-CAfile", cafile])
    proc = subprocess.run(cmd, input=b"", capture_output=True, check=False, timeout=8)
    out = proc.stdout.decode("utf-8", errors="replace")
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise CtlError(f"openssl s_client 校验 {tls_addr} (SNI={probe_host}) 失败: {err or out[-200:]}")
    m = CERT_PEM_RE.search(out)
    if not m:
        raise CtlError(f"openssl s_client ({tls_addr} SNI={probe_host}) 未返回有效叶子证书")
    info = inspect_cert_pem(m.group(0))
    return info.leaf_sha256


def check_spec_against_control(
    expected: ExpectedSpec,
    actual_routes: dict[str, dict[str, Any]],
    actual_upstreams: dict[str, dict[str, int]],
) -> str | None:
    if set(actual_routes.keys()) != set(expected.routes.keys()):
        return (
            f"Route ID 集合不匹配 expected={sorted(expected.routes.keys())} "
            f"actual={sorted(actual_routes.keys())}"
        )
    for rid, exp_r in expected.routes.items():
        act_r = actual_routes[rid]
        if act_r.get("uri") != exp_r.get("uri"):
            return f"Route {rid} uri 不匹配 expected={exp_r.get('uri')!r} actual={act_r.get('uri')!r}"
        if act_r.get("upstream_id") != exp_r.get("upstream_id"):
            return (
                f"Route {rid} upstream_id 绑定不匹配 "
                f"expected={exp_r.get('upstream_id')!r} actual={act_r.get('upstream_id')!r}"
            )

    if set(actual_upstreams.keys()) != set(expected.upstreams.keys()):
        return (
            f"Upstream ID 集合不匹配 expected={sorted(expected.upstreams.keys())} "
            f"actual={sorted(actual_upstreams.keys())}"
        )
    for uid, exp_nodes in expected.upstreams.items():
        act_nodes = actual_upstreams[uid]
        if set(act_nodes.keys()) != set(exp_nodes.keys()):
            return (
                f"Upstream {uid} nodes 不匹配 expected={sorted(exp_nodes.keys())} "
                f"actual={sorted(act_nodes.keys())}"
            )
    return None


def verify_target(target: HostTarget, expected: ExpectedSpec) -> None:
    """有超时轮询抽查目标机：rev → 等待多 worker 沉降 → Control API 全集合与绑定/节点相等 → s_client 完整链/主机名/SHA-256 指纹。"""
    timeout_sec = float(os.environ.get("INGRESS_PROBE_TIMEOUT_SEC", str(DEFAULT_PROBE_TIMEOUT_SEC)))
    settle_sec = float(os.environ.get("INGRESS_POST_REV_SETTLE_SEC", str(DEFAULT_POST_REV_SETTLE_SEC)))

    deadline = time.monotonic() + timeout_sec
    last_err = ""
    while True:
        try:
            rev = probe_target_rev(target)
            if rev == expected.rev:
                break
            last_err = f"rev 尚未收敛 expected={expected.rev} actual={rev}"
        except Exception as exc:
            last_err = str(exc)
        if time.monotonic() >= deadline:
            raise CtlError(f"主机 {target.name} rev 核验超时: {last_err}")
        time.sleep(0.3)

    if settle_sec > 0:
        time.sleep(settle_sec)

    deadline = time.monotonic() + timeout_sec
    last_err = ""
    while True:
        try:
            act_routes, act_upstreams = probe_control_entities(target)
            diff_err = check_spec_against_control(expected, act_routes, act_upstreams)
            if diff_err is None:
                break
            last_err = diff_err
        except Exception as exc:
            last_err = str(exc)
        if time.monotonic() >= deadline:
            raise CtlError(f"主机 {target.name} Control API 核验失败: {last_err}")
        time.sleep(0.3)

    for ssl_id, snis, exp_sha256 in expected.ssls:
        for sni in snis:
            deadline = time.monotonic() + timeout_sec
            last_err = ""
            while True:
                try:
                    got_sha256 = probe_tls_leaf_sha256(target.tls_addr, sni)
                    if got_sha256 == exp_sha256:
                        break
                    last_err = (
                        f"ssl_id={ssl_id} SNI={sni} 证书指纹不匹配 "
                        f"expected={exp_sha256} actual={got_sha256}"
                    )
                except Exception as exc:
                    last_err = str(exc)
                if time.monotonic() >= deadline:
                    raise CtlError(f"主机 {target.name} TLS 握手核验失败: {last_err}")
                time.sleep(0.3)


def print_cluster_summary(target_rev: str, host_results: dict[str, dict[str, str]]) -> None:
    print(f"发布状态汇总 (expected_rev={target_rev}):", file=sys.stderr)
    for name, info in host_results.items():
        print(
            f"  - {name}: status={info.get('status')} actual_rev={info.get('actual_rev', 'unknown')} "
            f"detail={info.get('detail', '')}",
            file=sys.stderr,
        )


def deploy_to_all_hosts(
    home: Path,
    doc: dict[str, Any],
    prom_text: str,
    rev: str,
    *,
    targets: list[HostTarget] | None = None,
) -> None:
    resolved_targets = targets if targets is not None else publish_targets(home)
    expected = spec_from_apisix_doc(doc)
    doc_json = json.dumps(doc, indent=2, ensure_ascii=False, sort_keys=True) + "\n"

    host_results: dict[str, dict[str, str]] = {
        t.name: {"status": "pending", "actual_rev": "unchanged", "detail": ""} for t in resolved_targets
    }
    save_deploy_state(home, {"target_rev": rev, "updated_at": int(time.time()), "hosts": host_results})

    for target in resolved_targets:
        prev_spec: ExpectedSpec | None = None
        try:
            if target.kind == "local":
                prev_spec = write_live_dir_local(Path(target.live_dir), doc_json, prom_text, save_prev=True)
            else:
                prev_spec = write_live_dir_ssh(target, doc_json, prom_text)
            verify_target(target, expected)
            host_results[target.name] = {"status": "ok", "actual_rev": rev, "detail": "verified"}
            save_deploy_state(home, {"target_rev": rev, "updated_at": int(time.time()), "hosts": host_results})
            print(f"[OK] {target.name}: rev={rev} 抽查通过")
        except Exception as exc:
            err_msg = str(exc)
            print(f"[FAIL] {target.name}: {err_msg}，开始回滚该台并熔断停止后续分发", file=sys.stderr)
            if prev_spec is not None:
                try:
                    if target.kind == "local":
                        rb_spec = rollback_live_dir_local(Path(target.live_dir))
                    else:
                        rb_spec = rollback_live_dir_ssh(target)
                    verify_target(target, rb_spec)
                    host_results[target.name] = {
                        "status": "rolled_back",
                        "actual_rev": rb_spec.rev,
                        "detail": f"failed={err_msg}; rolled back & verified",
                    }
                    print(f"[ROLLBACK OK] {target.name}: 已回滚并复验旧版本 rev={rb_spec.rev}", file=sys.stderr)
                except Exception as rb_exc:
                    host_results[target.name] = {
                        "status": "rollback_failed_unknown",
                        "actual_rev": "unknown",
                        "detail": f"failed={err_msg}; rollback_failed={rb_exc}",
                    }
                    print(
                        f"[ALERT] {target.name} 自动回滚或复验失败，远端状态未知: {rb_exc}",
                        file=sys.stderr,
                    )
            else:
                host_results[target.name] = {
                    "status": "failed_unknown",
                    "actual_rev": "unknown",
                    "detail": f"failed={err_msg}; no previous config to rollback",
                }
                print(
                    f"[ALERT] {target.name} 无上一份有效备份可回滚，请立即人工核查远端状态",
                    file=sys.stderr,
                )
            save_deploy_state(home, {"target_rev": rev, "updated_at": int(time.time()), "hosts": host_results})
            print_cluster_summary(rev, host_results)
            raise CtlError(
                f"发布在 {target.name} 中止（其余未发布主机未受影响）。"
                "请排查后执行 `apisix-ctl.sh status` 与 `apisix-ctl.sh apply` 重新收敛。"
            ) from exc

    clear_deploy_state(home)
    print(f"全部 {len(resolved_targets)} 台接入机已收敛至 rev={rev}")


def _check_clean_for_init(home: Path) -> None:
    """持锁检查是否允许首次初始化：始终忽略 state/.ctl.lock 与仅含该锁文件的 state/ 目录。"""
    rfile = routes_file(home)
    if rfile.exists():
        raise CtlError(
            f"目录 {home} 已存在路由清单 {rfile}，禁止重复执行 `render --init` 覆盖；"
            "若首次渲染中断请执行不带 --init 的 `apisix-ctl.sh render` 续完"
        )
    leftovers: list[str] = []
    if home.is_dir():
        for entry in sorted(home.iterdir()):
            if entry.name == "state" and entry.is_dir():
                for sub in sorted(entry.iterdir()):
                    if sub.name != ".ctl.lock":
                        leftovers.append(f"state/{sub.name}")
            else:
                leftovers.append(entry.name)
    if leftovers:
        raise CtlError(
            f"目录 {home} 已存在部署痕迹（{', '.join(leftovers)}）但缺少 state/routes.json，"
            "禁止用 `render --init` 覆盖；请核查或从备份恢复路由清单"
        )


def cmd_render(home: Path, out_dir_arg: str | None, init_mode: bool) -> None:
    with acquire_ctl_lock(home):
        resolve_secret_perm_policy()
        out_dir = reject_repo_path(Path(out_dir_arg), "--out-dir") if out_dir_arg else live_dir(home)
        if init_mode:
            _check_clean_for_init(home)
            save_routes_state(home, {})
        doc, prom_text, rev = build_apisix_artifacts(home)
        doc_json = json.dumps(doc, indent=2, ensure_ascii=False, sort_keys=True) + "\n"
        write_live_dir_local(out_dir, doc_json, prom_text, save_prev=False)
        prefix = "[init] 已初始化空路由清单并合成" if init_mode else "已本地合成"
        print(f"{prefix} {out_dir / 'apisix.json'} 与 ssl_metrics.prom (rev={rev})")


def _find_addr_owner(areas: dict[str, dict[str, Any]], addr: str) -> tuple[str, str] | None:
    for area_key, item in areas.items():
        for node, existing_addr in (item.get("gates") or {}).items():
            if existing_addr == addr:
                return area_key, node
    return None


def _mutate_gate_registry(
    home: Path,
    op: str,
    game_raw: str,
    area_raw: str,
    node_raw: str,
    addr_raw: str,
    new_addr_raw: str | None,
) -> None:
    """gate-add / gate-move / gate-remove 共用的唯一变更流程。"""
    with acquire_ctl_lock(home):
        # 1. 上次未收敛不得返回成功（即使本次请求是幂等无变化）
        require_converged(home)

        # 2. 参数与当前磁盘名单严格校验
        game = validate_game(game_raw)
        area_id = validate_area_id(area_raw)
        node = validate_gate_node_name(node_raw)
        addr = validate_upstream_addr(addr_raw)
        new_addr = validate_upstream_addr(new_addr_raw) if new_addr_raw is not None else None

        areas = load_routes_state(home)
        area_key = f"{game}/area_{area_id}"
        candidate = copy.deepcopy(areas)
        existing_area = candidate.get(area_key)
        existing_gates: dict[str, str] = existing_area["gates"] if existing_area else {}
        current_addr = existing_gates.get(node)

        if op == "gate-add":
            if current_addr is not None:
                if current_addr == addr:
                    print(f"[noop] {area_key} 节点 {node} 已登记为 {addr}（幂等无变化）")
                    return
                raise CtlError(
                    f"大区 {area_key} 节点 {node} 已登记为 {current_addr}（不能用 gate-add 覆盖为 {addr}，改址请使用 gate-move）"
                )
            owner = _find_addr_owner(candidate, addr)
            if owner is not None:
                raise CtlError(f"上游地址冲突: {addr} 已被 {owner[0]}/{owner[1]} 占用")
            if existing_area is None:
                candidate[area_key] = {"game": game, "area_id": area_id, "gates": {node: addr}}
            else:
                existing_gates[node] = addr
                candidate[area_key]["gates"] = {k: existing_gates[k] for k in sorted(existing_gates.keys())}
            print(f"大区 {area_key} 新增 gate: + {node}={addr}")

        elif op == "gate-move":
            assert new_addr is not None
            if current_addr is None:
                raise CtlError(f"大区 {area_key} 不存在节点 {node}，无法迁移")
            if current_addr == new_addr:
                print(f"[noop] {area_key} 节点 {node} 已位于目标地址 {new_addr}（幂等无变化）")
                return
            if current_addr != addr:
                raise CtlError(
                    f"大区 {area_key} 节点 {node} 当前地址为 {current_addr}，与期望原地址 {addr} 不匹配，拒绝迁移"
                )
            owner = _find_addr_owner(candidate, new_addr)
            if owner is not None and owner != (area_key, node):
                raise CtlError(f"目标上游地址冲突: {new_addr} 已被 {owner[0]}/{owner[1]} 占用")
            existing_gates[node] = new_addr
            candidate[area_key]["gates"] = {k: existing_gates[k] for k in sorted(existing_gates.keys())}
            print(f"大区 {area_key} 迁移 gate: ~ {node} {addr} -> {new_addr}")

        elif op == "gate-remove":
            if current_addr is None:
                print(f"[noop] {area_key} 节点 {node} 已不存在（幂等无变化）")
                return
            if current_addr != addr:
                raise CtlError(
                    f"大区 {area_key} 节点 {node} 当前地址为 {current_addr}，与期望移除地址 {addr} 不匹配（防旧任务误删迁移后节点）"
                )
            del existing_gates[node]
            if not existing_gates:
                del candidate[area_key]
            else:
                candidate[area_key]["gates"] = {k: existing_gates[k] for k in sorted(existing_gates.keys())}
            print(f"大区 {area_key} 移除 gate: - {node}={addr}")
        else:
            raise CtlError(f"未知 gate 变更操作: {op}")

        # 3. 写盘前先在内存合成候选配置并校验 hosts.list
        doc, prom_text, rev = build_apisix_artifacts(home, areas_override=candidate)
        targets = publish_targets(home)

        # 4. 先标记待发布，再原子落盘名单，再逐台分发核验，全体通过才清标记
        pending_hosts = {
            t.name: {"status": "pending", "actual_rev": "unchanged", "detail": ""} for t in targets
        }
        save_deploy_state(home, {"target_rev": rev, "updated_at": int(time.time()), "hosts": pending_hosts})
        save_routes_state(home, candidate)
        deploy_to_all_hosts(home, doc, prom_text, rev, targets=targets)


def cmd_ssl_set(
    home: Path, ssl_id_raw: str, cert_path_s: str, key_path_s: str, snis_raw: str, render_only: bool
) -> None:
    with acquire_ctl_lock(home):
        require_converged(home)
        # 严格校验 routes.json 存在且合法，绝不在名单缺失时修改证书或分发
        areas = load_routes_state(home)
        targets: list[HostTarget] | None = None
        if render_only:
            resolve_secret_perm_policy()
        else:
            targets = publish_targets(home)
        ssl_id = validate_ssl_id(ssl_id_raw)
        snis = parse_sni_list(snis_raw)
        cpath = Path(cert_path_s)
        kpath = Path(key_path_s)
        if not cpath.is_file():
            raise CtlError(f"找不到证书文件: {cpath}")
        if not kpath.is_file():
            raise CtlError(f"找不到私钥文件: {kpath}")
        cert_pem = cpath.read_text(encoding="utf-8")
        key_pem = kpath.read_text(encoding="utf-8")
        info = verify_cert_and_key(cert_pem, key_pem, snis)

        # 落盘前先构造候选证书集合并在内存校验 SNI 冲突与合成产物
        existing_certs = load_all_certs(home)
        candidate_certs: list[dict[str, Any]] = []
        for existing in existing_certs:
            if existing["id"] == ssl_id:
                continue
            overlap = sorted(set(existing["snis"]) & set(snis))
            if overlap:
                raise CtlError(
                    f"证书 SNI 冲突: {overlap!r} 已被证书 {existing['id']!r} 占用（拒绝写入 {ssl_id!r}）"
                )
            candidate_certs.append(existing)
        candidate_certs.append(
            {
                "id": ssl_id,
                "snis": snis,
                "cert": cert_pem,
                "key": key_pem,
                "leaf_sha256": info.leaf_sha256,
                "not_before": info.not_before,
                "not_after": info.not_after,
            }
        )
        candidate_certs.sort(key=lambda c: c["id"])
        doc, prom_text, rev = build_apisix_artifacts(home, areas_override=areas, certs_override=candidate_certs)

        if not render_only:
            assert targets is not None
            pending_hosts = {
                t.name: {"status": "pending", "actual_rev": "unchanged", "detail": ""} for t in targets
            }
            save_deploy_state(home, {"target_rev": rev, "updated_at": int(time.time()), "hosts": pending_hosts})

        certs_root = reject_repo_path(certs_dir(home), "证书根目录")
        dst_dir = reject_repo_path(certs_root / ssl_id, f"证书目录 {ssl_id}")
        reject_repo_path(dst_dir / "key.pem", f"证书私钥 {ssl_id}")
        reject_repo_path(dst_dir / "cert.pem", f"证书文件 {ssl_id}")
        reject_repo_path(dst_dir / "meta.json", f"证书元数据 {ssl_id}")
        dst_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(certs_root, 0o700)
        os.chmod(dst_dir, 0o700)
        atomic_write_text(dst_dir / "cert.pem", cert_pem, 0o644)
        atomic_write_text(dst_dir / "key.pem", key_pem, 0o600)
        atomic_write_text(
            dst_dir / "meta.json",
            json.dumps(
                {
                    "id": ssl_id,
                    "snis": snis,
                    "leaf_sha256": info.leaf_sha256,
                    "not_before": info.not_before,
                    "not_after": info.not_after,
                },
                indent=2,
                ensure_ascii=False,
            )
            + "\n",
            0o644,
        )
        print(
            f"证书 {ssl_id} 校验通过 snis={snis} sha256={info.leaf_sha256} "
            f"remaining_days={(info.not_after - int(time.time())) // 86400}"
        )

        if render_only:
            doc_json = json.dumps(doc, indent=2, ensure_ascii=False, sort_keys=True) + "\n"
            write_live_dir_local(live_dir(home), doc_json, prom_text, save_prev=False)
            print(f"[render-only] 已保存证书 {ssl_id} 并合成 {live_dir(home) / 'apisix.json'} (rev={rev})")
            return

        deploy_to_all_hosts(home, doc, prom_text, rev, targets=targets)


def cmd_apply(home: Path) -> None:
    with acquire_ctl_lock(home):
        doc, prom_text, rev = build_apisix_artifacts(home)
        deploy_to_all_hosts(home, doc, prom_text, rev)


def cmd_status(home: Path, game_filter: str | None, area_filter: str | None) -> int:
    areas = load_routes_state(home)
    certs = load_all_certs(home)
    doc, _prom, rev = build_apisix_artifacts(home, areas_override=areas, certs_override=certs)
    expected = spec_from_apisix_doc(doc)
    pending = load_deploy_state(home)

    print(f"期望配置摘要: rev={rev} areas={len(areas)} certs={len(certs)}")
    if pending is not None:
        print(f"[WARNING] 存在未收敛发布: target_rev={pending.get('target_rev')}")
        for hname, hinfo in (pending.get("hosts") or {}).items():
            print(f"  * {hname}: {hinfo}")

    print("路由清单:")
    for key in sorted(areas.keys()):
        item = areas[key]
        if game_filter and item.get("game") != game_filter:
            continue
        if area_filter and str(item.get("area_id")) != str(area_filter):
            continue
        gates_desc = ", ".join(f"{n}={a}" for n, a in sorted(item["gates"].items()))
        print(f"  - {key}: /g/{item['game']}/area_{item['area_id']}/ws -> {gates_desc}")

    now = int(time.time())
    print("TLS 证书:")
    for c in certs:
        rem_days = (c["not_after"] - now) // 86400
        print(f"  - {c['id']}: snis={c['snis']} remaining_days={rem_days} sha256={c['leaf_sha256']}")

    if not hosts_file(home).is_file():
        print(
            f"错误: 未配置接入机清单 {hosts_file(home)}，未执行任何实机核验（纯本地配置检查请使用 `apisix-ctl.sh render`）",
            file=sys.stderr,
        )
        return 1

    targets = parse_hosts_list(home)
    all_ok = True
    print("接入机实测抽查:")
    for target in targets:
        try:
            got_rev = probe_target_rev(target)
            act_routes, act_upstreams = probe_control_entities(target)
            diff_err = check_spec_against_control(expected, act_routes, act_upstreams)
            tls_err = None
            for ssl_id, snis, exp_sha in expected.ssls:
                for sni in snis:
                    got_sha = probe_tls_leaf_sha256(target.tls_addr, sni)
                    if got_sha != exp_sha:
                        tls_err = f"ssl={ssl_id} sni={sni} expected={exp_sha} actual={got_sha}"
                        break
                if tls_err:
                    break
            if got_rev == rev and diff_err is None and tls_err is None:
                print(f"  - {target.name}: OK (rev={got_rev})")
            else:
                all_ok = False
                print(
                    f"  - {target.name}: MISMATCH (expected_rev={rev} actual_rev={got_rev} "
                    f"control_err={diff_err} tls_err={tls_err})"
                )
        except Exception as exc:
            all_ok = False
            print(f"  - {target.name}: ERROR ({exc})")
    return 0 if (all_ok and pending is None) else 1


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="apisix-ctl.sh", description="APISIX Standalone JSON 公共接入层运维工具")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_render = sub.add_parser("render", help="纯本地校验并合成 apisix.json 与 ssl_metrics.prom（首次建环境加 --init）")
    p_render.add_argument("--init", action="store_true", help="在空目录初始化 version 2 空名单并渲染初始文件")
    p_render.add_argument("--out-dir", default=None, help="可选输出目录（默认 <INGRESS_HOME>/live）")

    p_add = sub.add_parser("gate-add", help="向指定大区登记一台 Gate 节点并灰度分发")
    p_add.add_argument("game")
    p_add.add_argument("area_id")
    p_add.add_argument("node")
    p_add.add_argument("addr", help="接入机可达的私网字面 ip:port（拒绝 127.0.0.1/0.0.0.0/公网/域名）")

    p_move = sub.add_parser("gate-move", help="迁移同名 Gate 节点地址（一次替换并灰度分发）")
    p_move.add_argument("game")
    p_move.add_argument("area_id")
    p_move.add_argument("node")
    p_move.add_argument("old_addr", help="原登记私网字面 ip:port")
    p_move.add_argument("new_addr", help="新私网字面 ip:port")

    p_rm = sub.add_parser("gate-remove", help="移除指定大区的 Gate 节点（末节点移除时同步删除大区路由与上游）")
    p_rm.add_argument("game")
    p_rm.add_argument("area_id")
    p_rm.add_argument("node")
    p_rm.add_argument("addr", help="当前登记私网字面 ip:port（防旧任务误删迁移后节点）")

    p_ssl = sub.add_parser("ssl-set", help="校验并导入/更新 TLS 证书与私钥并灰度分发")
    p_ssl.add_argument("ssl_id")
    p_ssl.add_argument("cert_file")
    p_ssl.add_argument("key_file")
    p_ssl.add_argument("snis", help="逗号分隔的 SNI 列表")
    p_ssl.add_argument("--render-only", action="store_true", help="仅保存证书并本地合成，不分发")

    sub.add_parser("apply", help="将当前期望真源分发至全部接入机并完成收敛核验")

    p_st = sub.add_parser("status", help="只读查看期望清单、未收敛状态与每台接入机实时状态")
    p_st.add_argument("game", nargs="?", default=None)
    p_st.add_argument("area_id", nargs="?", default=None)

    sub.add_parser("check-perms", help="只读静态预检 INGRESS_HOME 与私钥权限配置（不创建目录或锁文件）")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        home = resolve_ingress_home()
        if args.cmd == "render":
            cmd_render(home, args.out_dir, args.init)
            return 0
        if args.cmd == "gate-add":
            _mutate_gate_registry(home, "gate-add", args.game, args.area_id, args.node, args.addr, None)
            return 0
        if args.cmd == "gate-move":
            _mutate_gate_registry(
                home, "gate-move", args.game, args.area_id, args.node, args.old_addr, args.new_addr
            )
            return 0
        if args.cmd == "gate-remove":
            _mutate_gate_registry(home, "gate-remove", args.game, args.area_id, args.node, args.addr, None)
            return 0
        if args.cmd == "ssl-set":
            cmd_ssl_set(home, args.ssl_id, args.cert_file, args.key_file, args.snis, args.render_only)
            return 0
        if args.cmd == "apply":
            cmd_apply(home)
            return 0
        if args.cmd == "status":
            return cmd_status(home, args.game, args.area_id)
        if args.cmd == "check-perms":
            cmd_check_perms(home)
            return 0
        raise CtlError(f"未知命令: {args.cmd}")
    except CtlError as exc:
        print(f"错误: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
