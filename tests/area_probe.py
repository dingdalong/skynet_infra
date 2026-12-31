"""共享开发联调。只在测试大区写探针，凭证不出现在命令行或测试报告中。"""
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import urllib.parse
import urllib.request


def env(path):
    return dict(line.split("=", 1) for line in path.read_text().splitlines()
                if "=" in line and not line.startswith("#"))


def databases(state, areas):
    def run(service, *args):
        return subprocess.check_output([
            "docker", "exec", "-e", "USER_NAME", "-e", "PASSWORD", "-e", "AREAS",
            f"skynet-infra-dev-data-{service}-1", *args,
        ], env=variables, text=True)

    for own in areas:
        grant = state / "grants" / f"{own}.env"
        assert grant.stat().st_mode & 0o777 == 0o600
        values = env(grant)
        assert values["APP_NAME"] + "_" + values["AREA_ID"] == own
        assert values["MONGO_USERNAME"] == values["REDIS_USERNAME"] == "app_" + own
        variables = dict(os.environ, USER_NAME="app_" + own, PASSWORD=values["MONGO_PASSWORD"],
                         AREAS=" ".join([own, *(area for area in areas if area != own)]))
        run("mongo", "mongosh", "--quiet", "--eval", """
            const [own, ...others] = process.env.AREAS.split(" ");
            db.getSiblingDB("admin").auth(process.env.USER_NAME, process.env.PASSWORD);
            const probe = name => db.getSiblingDB(name).isolation_probe;
            probe(own).updateOne({_id:1}, {$set:{area:own}}, {upsert:true});
            if (probe(own).findOne({_id:1}).area !== own) quit(1);
            for (const other of others) {
                for (const op of [c => c.findOne({}), c => c.insertOne({area:own})]) {
                    try { op(probe(other)); quit(1); }
                    catch (e) { if (e.code !== 13) throw e; }
                }
            }
        """)
        variables["PASSWORD"] = values["REDIS_PASSWORD"]
        run("redis", "sh", "-ec", """
            export REDISCLI_AUTH="$PASSWORD"
            cli() { redis-cli --raw --user "$USER_NAME" "$@"; }
            set -- $AREAS
            own=$1
            shift
            test "$(cli set "$own:probe" "$own")" = OK
            test "$(cli get "$own:probe")" = "$own"
            for other do
                cli get "$other:probe" | grep -q '^NOPERM'
                cli set "$other:probe" forbidden | grep -q '^NOPERM'
            done
            cli acl users | grep -q '^NOPERM'
        """)
    print("OK: MongoDB 和 Redis 本区读写成功，所有跨区读写均被拒绝")


def monitoring(state, areas):
    cfg = env(state / "envs/monitor.local.env")
    host = cfg["CENTER_BIND_HOST"]
    port = cfg.get("GRAFANA_PORT", "3000")
    auth = base64.b64encode(("admin:" + cfg["GRAFANA_ADMIN_PASSWORD"]).encode()).decode()

    def get(path, **params):
        url = f"http://{host}:{port}/api/" + path + "?" + urllib.parse.urlencode(params)
        req = urllib.request.Request(url, headers={"Authorization": "Basic " + auth})
        with urllib.request.urlopen(req, timeout=8) as resp:
            return json.load(resp)

    dashboard = get("dashboards/uid/skynet-game-overview")["dashboard"]
    assert {"app", "area"} <= {v["name"] for v in dashboard["templating"]["list"]}
    proxy = "datasources/proxy/uid/"
    deadline = time.monotonic() + 100
    for db in areas:
        app, area = db.rsplit("_", 1)
        labels = f'app="{app}",area="{area}"'
        expected = {f"{app}-{area}-{svc}": f"dev-{app.replace('_', '-')}-{area}-{svc}-1"
                    for svc in ("game", "gate", "center")}
        while True:
            metrics = get(proxy + "prometheus/api/v1/query", query='up{job="skynet",' + labels + '}')
            up = {row["metric"]["node"]: row["metric"]["container"]
                  for row in metrics["data"]["result"] if row["value"][1] == "1"}
            logs = get(proxy + "loki/loki/api/v1/series", **{"match[]": "{" + labels + "}"})
            streams = {row["container"] for row in logs["data"]}
            if up == expected and streams == set(expected.values()):
                break
            if time.monotonic() > deadline:
                raise AssertionError(f"{db}: {up=} {streams=} {expected=}")
            time.sleep(2)
    print("OK: Grafana 登录、游戏看板、Prometheus 和 Loki 各区精确匹配 3 个容器")


if __name__ == "__main__":
    mode, directory, *names = sys.argv[1:]
    assert len(names) == len(set(names)) == 3
    {"db": databases, "monitor": monitoring}[mode](Path(directory), names)
