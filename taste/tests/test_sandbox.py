"""The chat's tool server runs in a macOS sandbox (sandbox.sb) and refuses to run outside one, and Claude can only
propose additions to the user's own albums. Runs the real sandbox; nothing leaves the Mac (the network probe is a
closed port on this machine, refused by the sandbox before any packet goes out)."""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

from taste import index, mcp_server

pytestmark = pytest.mark.skipif(not Path("/usr/bin/sandbox-exec").exists(), reason="macOS only")

PROBE = """
import json, os, subprocess
from taste.mcp_server import confinement_problem, _can_ask_resolver
out = {"problem": confinement_problem(), "resolver": _can_ask_resolver()}
out["open"] = subprocess.run(["/usr/bin/open", "-g", "/System/Applications/Calculator.app"], capture_output=True).returncode
try:
    open(os.path.expanduser("~/.zsh_history")).read(1); out["history"] = "read"
except PermissionError:
    out["history"] = "blocked"
except FileNotFoundError:
    out["history"] = "missing"
for name, path in [("ssh", "~/.ssh"), ("other_apps", "~/Library/Application Support"), ("documents", "~/Documents")]:
    try:
        os.listdir(os.path.expanduser(path)); out[name] = "read"
    except PermissionError:
        out[name] = "blocked"
    except FileNotFoundError:
        out[name] = "missing"
for name, path in [("policy", os.environ["SUPPORT"] + "/cloud.json"), ("code", os.environ["CODE"])]:
    try:
        open(path, "a").close(); out["write_" + name] = "written"
    except PermissionError:
        out["write_" + name] = "blocked"
print(json.dumps(out))
"""


@pytest.fixture
def support(monkeypatch):
    # Not under $TMPDIR: the sandbox lets the server write there, and the real index never lives there.
    import shutil
    import tempfile
    d = Path(tempfile.mkdtemp(prefix="esoji-sandbox-test-", dir=Path.home() / "Library/Caches"))
    monkeypatch.setenv("LIBRARY_INDEX", str(d / "index.sqlite"))
    db = index.connect()
    db.execute("INSERT INTO assets(uuid, created, kind, people) VALUES ('a', 1, 0, 'Alex Rivera'), ('b', 2, 0, '')")
    db.execute("INSERT INTO album_members(album_id, uuid) VALUES ('MINE/L0/040', 'a')")
    db.commit()
    (d / "cloud.json").write_text(json.dumps({"claude": True, "names": False}))
    mcp_server._local_state.db = None
    yield d
    mcp_server._local_state.db = None
    shutil.rmtree(d, ignore_errors=True)


def sandboxed(support: Path, *program: str) -> list[str]:
    cmd = mcp_server.sandboxed_command(support / "index.sqlite")
    return cmd[:-2] + list(program)          # the same sandbox, a different program inside it


def test_outside_the_sandbox_the_server_refuses():
    assert mcp_server.confinement_problem() is not None
    assert mcp_server._can_ask_resolver()              # reachable here, so "refused" inside the sandbox is the sandbox
    r = subprocess.run([sys.executable, "-m", "taste.cli", "mcp"], input="", capture_output=True, text=True, timeout=60)
    assert r.returncode == 78 and "refusing to start outside its sandbox" in r.stderr


def test_inside_the_sandbox_network_writes_and_private_folders_are_blocked(support):
    env = {**os.environ, "SUPPORT": str(support), "CODE": mcp_server.__file__}
    r = subprocess.run(sandboxed(support, sys.executable, "-c", PROBE), capture_output=True, text=True, timeout=60, env=env)
    out = json.loads(r.stdout.strip().splitlines()[-1])
    assert out["problem"] is None                      # no network, no name lookups, no writes outside the index
    assert out["resolver"] is False                    # the resolver's socket is refused, so no lookup can leave
    assert out["open"] != 0                            # can't ask macOS to open a link or an app for it
    assert out["history"] in ("blocked", "missing")
    assert out["write_policy"] == "blocked"            # can't turn on sharing names, or Claude
    assert out["write_code"] == "blocked"              # can't change code esoji runs later
    for k in ("ssh", "other_apps", "documents"):
        assert out[k] in ("blocked", "missing"), k


def test_the_sandboxed_server_answers_and_writes_only_proposals(support):
    msgs = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize",
         "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "search", "arguments": {"sort": "date"}}},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "library_stats", "arguments": {}}},
        {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "show", "arguments": {"photos": "S1", "title": "t"}}},
    ]
    p = subprocess.Popen(mcp_server.sandboxed_command(support / "index.sqlite"), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.DEVNULL, text=True, env={**os.environ, "LIBRARY_INDEX": str(support / "index.sqlite"),
                                                                   "HF_HUB_OFFLINE": "1"})
    replies = {}
    for m in msgs:
        p.stdin.write(json.dumps(m) + "\n")
        p.stdin.flush()
        if "id" in m:
            while True:
                e = json.loads(p.stdout.readline())
                if e.get("id") == m["id"]:
                    replies[m["id"]] = e
                    break
    p.stdin.close()
    p.wait(timeout=30)
    found = replies[2]["result"]["content"][0]["text"]
    assert json.loads(found)["set"] == "S1" and '"a"' not in found       # a handle, never the photos' ids
    stats_text = replies[3]["result"]["content"][0]["text"]
    stats = json.loads(stats_text)
    assert stats["assets"] == 2 and stats["people"] == {"PERSON_A": 1} and "Alex" not in stats_text   # aliases inside the sandbox
    assert json.loads(replies[4]["result"]["content"][0]["text"])["shown"] == 2


def test_album_tools_only_take_the_users_albums(support):
    from taste import handles as H
    d = mcp_server.db()
    photos = H.new_set(d, ["a"])
    shared, mine = H.album(d, "SHARED/L0/999"), H.album(d, "MINE/L0/040")
    assert "error" in mcp_server.plan_add_to_album(shared, "Beach", photos=photos)
    assert "error" in mcp_server.suggest_for_album(shared, "Beach")
    assert "error" in mcp_server.plan_add_to_album("MINE/L0/040", "Beach", photos=photos)   # a raw album id isn't a handle
    assert mcp_server.plan_add_to_album(mine, "Beach", photos=photos)["status"] == "proposed"


def test_tools_drop_unknown_ids_and_cap_sizes(support):
    from taste import handles as H
    s = H.new_set(mcp_server.db(), ["a", "a", "nope", "b"])
    shown = mcp_server.show([f"{s}.0", f"{s}.1", f"{s}.2", f"{s}.3", "a", 7], "x" * 500)   # raw ids aren't accepted
    assert shown["shown"] == 2 and shown["dropped"] == 4
    view = mcp_server.db().execute("SELECT title, uuids FROM views ORDER BY id DESC LIMIT 1").fetchone()
    assert json.loads(view["uuids"]) == ["a", "b"] and len(view["title"]) == mcp_server.MAX_TITLE
    assert "error" in mcp_server.plan_album("Fake", [{"ref": "S99.0"}, {"uuid": "a"}])
    p = mcp_server.plan_hearts("Real", [{"ref": f"{s}.0", "confidence": 9}, {"ref": f"{s}.1"}, {"ref": "ghost"}])
    assert p["items"] == 1
    items = json.loads(mcp_server.db().execute("SELECT items FROM plans WHERE id = ?", (p["plan_id"],)).fetchone()[0])
    assert items == [{"uuid": "a", "confidence": 1.0, "reason": ""}]
    assert len(mcp_server._known(["a"] * 10 + [f"x{i}" for i in range(20000)])) == 1
