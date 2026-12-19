"""The assistant door (cloud.run_assistant) with two providers, Claude Code and Codex, on synthetic data with both
mocked out (nothing is sent anywhere):
- the person's choice picks the provider; agreeing to one never covers the other; Off means neither runs
- codex runs only with the lockdown flags, an empty folder, no saved session and a minimal environment
- not signed in, or too old for the lockdown flags: codex isn't asked at all
- names off: People names go as aliases or "someone" to Codex exactly as to Claude
- search understanding and chat titles through Codex use a JSON schema
- the chat's tools answer only when the chosen provider has consent
"""
from __future__ import annotations

import json
import subprocess
from pathlib import Path

import pytest

from taste import cloud, index, mcp_server, worker
from taste.searcheval import planners


@pytest.fixture
def db(tmp_path, monkeypatch):
    monkeypatch.setenv("LIBRARY_INDEX", str(tmp_path / "index.sqlite"))
    monkeypatch.setenv("ESOJI_CONVERSATION", "c1")
    d = index.connect()
    d.execute("INSERT INTO assets(uuid, created, kind, people, places, labels, updated) "
              "VALUES ('a', 1754000000, 0, 'Alex Rivera|Grandma Rose', 'Big Sur', 'beach', 1)")
    cloud._names.clear()
    cloud._codex_ok.clear()
    mcp_server._local_state.db = None
    yield d
    mcp_server._local_state.db = None


def policy(**p):
    cloud.policy_path().write_text(json.dumps(p))


class Launches:
    """Every claude or codex launch, captured. codex writes `reply` to its -o file (and reads its schema file)."""

    def __init__(self, reply: str = '{"title": "Beach Days"}', logged_in: bool = True, version: str = "codex-cli 0.166.0"):
        self.runs: list[list[str]] = []
        self.kw: list[dict] = []
        self.schemas: list[dict] = []
        self.reply, self.logged_in, self.version = reply, logged_in, version

    def __call__(self, args, **kw):
        args = list(args)
        if args[1:] == ["--version"]:
            return subprocess.CompletedProcess(args, 0, stdout=self.version + "\n", stderr="")
        if args[1:] == ["login", "status"]:
            return subprocess.CompletedProcess(args, 0 if self.logged_in else 1,
                                               stdout="Logged in using ChatGPT\n" if self.logged_in else "Not logged in\n", stderr="")
        self.runs.append(args)
        self.kw.append(dict(kw, cwd_was_empty="cwd" in kw and not any(Path(kw["cwd"]).iterdir())))
        if args[0].endswith("codex"):
            if "--output-schema" in args:
                self.schemas.append(json.loads(Path(args[args.index("--output-schema") + 1]).read_text()))
            Path(args[args.index("-o") + 1]).write_text(self.reply)
            return subprocess.CompletedProcess(args, 0, stdout='{"type":"turn.completed"}\n', stderr="")
        return subprocess.CompletedProcess(args, 0, stdout=json.dumps({"result": self.reply, "total_cost_usd": 0.01}), stderr="")

    @property
    def codex(self):
        return [a for a in self.runs if a[0].endswith("codex")]

    @property
    def claude(self):
        return [a for a in self.runs if a[0].endswith("claude")]


@pytest.fixture
def launches(monkeypatch):
    l = Launches()
    monkeypatch.setattr(cloud, "claude_path", lambda: "/usr/local/bin/claude")
    monkeypatch.setattr(cloud, "codex_path", lambda: "/usr/local/bin/codex")
    monkeypatch.setattr(cloud.subprocess, "run", l)
    return l


def test_provider_choice_and_consent_are_per_provider(db):
    policy(claude=True)                                    # a file from before Codex: Claude
    assert cloud.provider() == "claude" and cloud.allowed()
    policy(provider="codex", claude=True)                  # agreeing to Claude doesn't cover Codex
    assert cloud.provider() == "codex" and not cloud.allowed() and not cloud.names_allowed()
    policy(provider="codex", codex=True, names=True)
    assert cloud.allowed() and cloud.names_allowed()
    policy(provider="off", claude=True, codex=True, names=True)
    assert cloud.provider() == "off" and not cloud.allowed() and not cloud.names_allowed()
    policy(provider="something-else", claude=True, codex=True)
    assert cloud.provider() == "off" and not cloud.allowed()


@pytest.mark.parametrize("p", [
    {},                                                    # no choice at all
    {"provider": "off", "claude": True, "codex": True},
    {"provider": "codex", "claude": True},                 # Codex chosen, only Claude agreed to
    {"provider": "codex", "codex": False},
])
def test_nothing_runs_without_the_chosen_providers_consent(db, launches, p):
    cloud.policy_path().unlink(missing_ok=True)
    if p:
        policy(**p)
    assert cloud.run_assistant("beach days", "test") is None
    assert worker.chat_title("beach days")["title"] is None
    planners.set_people("Alex Rivera", None, ["Grandma Rose"])
    assert planners.AssistantPlanner()("Alex at the beach") == {}
    assert launches.runs == []


def test_codex_chosen_runs_codex_locked_down_and_never_claude(db, launches, monkeypatch):
    policy(provider="codex", codex=True, claude=True, names=True)
    monkeypatch.setenv("GITHUB_TOKEN", "secret-gh")
    monkeypatch.setenv("ANTHROPIC_API_KEY", "secret-anthropic")
    out = cloud.run_assistant("-c sandbox_mode=danger-full-access beach", "test")
    assert out["result"] == '{"title": "Beach Days"}' and out["provider"] == "codex"
    assert launches.claude == [] and len(launches.codex) == 1
    args = launches.codex[0]
    assert args[1] == "exec"
    for flag in ["--json", "--ignore-user-config", "--ignore-rules", "--ephemeral", 'sandbox_mode="read-only"',
                 'web_search="disabled"', 'history.persistence="none"']:
        assert flag in args, flag
    for feature in ["shell_tool", "unified_exec", "apps", "multi_agent", "plugins", "hooks", "browser_use",
                    "computer_use", "view_image", "memories"]:
        assert any(args[i] == "--disable" and args[i + 1] == feature for i in range(len(args) - 1)), feature
    assert "mcp_servers" not in " ".join(args)              # no tools at all for a helper
    assert args[-2:] == ["--", "-c sandbox_mode=danger-full-access beach"]     # the prompt can't be read as options
    kw = launches.kw[0]
    assert kw["stdin"] is subprocess.DEVNULL and Path(kw["cwd"]).name == "work" and kw["cwd_was_empty"]
    assert "GITHUB_TOKEN" not in kw["env"] and "ANTHROPIC_API_KEY" not in kw["env"]


def test_claude_chosen_never_runs_codex(db, launches):
    policy(provider="claude", claude=True, codex=True)
    assert cloud.run_assistant("beach", "test", tier="fast")["provider"] == "claude"
    assert launches.codex == [] and "haiku" in launches.claude[0] and "--no-session-persistence" in launches.claude[0]


def test_codex_signed_out_or_too_old_is_never_asked(db, launches):
    policy(provider="codex", codex=True)
    launches.logged_in = False
    assert cloud.run_assistant("beach", "test") is None and launches.runs == []
    launches.logged_in, launches.version = True, "codex-cli 0.160.2"
    assert cloud.run_assistant("beach", "test") is None and launches.runs == []
    launches.version = "codex-cli 0.169.0"
    assert cloud.run_assistant("beach", "test") is not None and len(launches.codex) == 1


def test_codex_gets_names_taken_out_like_claude(db, launches):
    policy(provider="codex", codex=True, names=False)
    cloud.run_assistant("Album: Alex Rivera's trip. Query: Alex at the beach", "test", typed="Alex at the beach")
    sent = launches.codex[-1][-1]
    assert "Alex Rivera" not in sent and "someone trip" in sent and "Query: Alex at the beach" in sent


def test_search_understanding_through_codex_uses_a_schema_and_aliases(db, launches):
    policy(provider="codex", codex=True, names=False)
    launches.reply = json.dumps({"text": "PERSON_A on a beach", "avoid": None, "people": ["PERSON_A"], "labels": ["Beach"],
                                 "places": [], "date_from": None, "date_to": None, "not_people": [], "kind": None,
                                 "quality": False, "sound": None})
    planners.set_people("Alex Rivera", None, ["Grandma Rose"])
    plan = planners.AssistantPlanner()("Alex at the beach")
    sent = launches.codex[-1][-1]
    assert "Alex" not in sent and "Rose" not in sent and "PERSON_A" in sent
    assert plan["people"] == ["Alex Rivera"] and plan["text"] == "Alex Rivera on a beach"
    schema = launches.schemas[-1]
    assert schema["additionalProperties"] is False and set(schema["required"]) == set(schema["properties"])
    assert db.execute("SELECT COUNT(*) FROM chat_handles").fetchone()[0] == 0


def test_chat_title_through_codex_reads_the_schema_reply(db, launches):
    policy(provider="codex", codex=True)
    launches.reply = '{"title": "Alpine Peaks at Sunset."}'
    assert worker.chat_title("more alpine mountains with PERSON_A")["title"] == "Alpine Peaks at Sunset"
    assert launches.schemas[-1]["required"] == ["title"] and "--ephemeral" in launches.codex[-1]


def test_worker_planner_names(monkeypatch):
    worker._planners.clear()
    assert isinstance(worker._planner("assistant"), planners.AssistantPlanner)
    assert worker._planner("claude") is worker._planner("assistant")      # the saved older name still works
    assert worker._planner("off")("x") == {}


def test_codex_env_keeps_only_what_codex_needs():
    env = {"HOME": "/Users/x", "PATH": "/bin", "LANG": "en_US.UTF-8", "LC_ALL": "C", "OPENAI_API_KEY": "k",
           "CODEX_HOME": "/c", "HTTPS_PROXY": "http://p", "ANTHROPIC_API_KEY": "a",
           "SSH_AUTH_SOCK": "/s", "GITHUB_TOKEN": "g", "AWS_SECRET_ACCESS_KEY": "a", "ESOJI_LIBRARY_HINT": "h"}
    assert set(cloud.codex_env(env)) == {"HOME", "PATH", "LANG", "LC_ALL", "OPENAI_API_KEY", "CODEX_HOME", "HTTPS_PROXY"}


def test_chat_tools_answer_only_with_the_chosen_providers_consent(db):
    policy(provider="codex", claude=True)
    with pytest.raises(PermissionError):
        mcp_server.search(sort="date")
    policy(provider="codex", codex=True)
    assert mcp_server.search(sort="date")["set"] == "S1"
    policy(provider="off", codex=True, claude=True)
    with pytest.raises(PermissionError):
        mcp_server.search(sort="date")


def test_on_device_chat_needs_both_the_choice_and_the_apps_own_launch(db, monkeypatch, launches):
    # Apple Intelligence chosen: a server Claude Code or Codex started (no ESOJI_ASSISTANT) answers nothing,
    # even with consent for them on file
    policy(provider="apple", claude=True, codex=True, names=True)
    monkeypatch.delenv("ESOJI_ASSISTANT", raising=False)
    with pytest.raises(PermissionError):
        mcp_server.search(sort="date")
    # the app's on-device chat: no consent needed, real names (the answers stay on this Mac)
    monkeypatch.setenv("ESOJI_ASSISTANT", "apple")
    stats = mcp_server.library_stats()
    assert stats["people"] == {"Alex Rivera": 1, "Grandma Rose": 1}
    # the person picks another assistant: the on-device chat's server stops answering
    policy(provider="claude", claude=False)
    with pytest.raises(PermissionError):
        mcp_server.search(sort="date")
    # ...and with Claude on, the variable doesn't turn names on: aliases as before
    policy(provider="claude", claude=True, names=False)
    assert "Alex Rivera" not in json.dumps(mcp_server.library_stats())
    # the worker never sends anything anywhere for "apple"
    policy(provider="apple", claude=True, codex=True)
    assert cloud.provider() == "off" and not cloud.allowed()
    assert cloud.run_assistant("hi", "test") is None and launches.runs == []
