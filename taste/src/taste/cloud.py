"""The one door to the assistant (Claude Code or Codex). Every cloud call in the worker goes through run_assistant,
which checks the person's choice first.

The app writes the choice to cloud.json next to the index (Settings > Privacy, or the consent sheet):
    {"provider": "apple"|"claude"|"codex"|"off", "claude": true|false, "codex": true|false, "names": true|false}
    provider  which assistant esoji uses. Missing (files from before Codex) means "claude". "apple" is the chat on
              Apple Intelligence's on-device model: nothing goes to any company, so the worker never sends anything
              for it (run_assistant answers None) and only the app's on-device chat may read the tools (on_device_chat)
    claude    the person agreed to send text to Claude (Anthropic): search text, album titles, dates, places, scene words
    codex     the same agreement for Codex (OpenAI). Agreeing to one never covers the other
    names     may it also send people's names from the library
The file is read on every call, so a long-running worker or the chat's tool server follows a change at once.
No file, an unreadable file or anything unexpected means no: cloud is off unless the person turned it on.

Photos never leave the Mac through here: only text in the prompt. scripts/check-safety.sh fails the build if any
other file starts `claude` or `codex`.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from .index import index_path

# Tool-free helpers: no built-in tools, no MCP servers (not even ones the user configured elsewhere), no settings
# files, no saved transcript.
LOCKED_DOWN = ["--tools", "", "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
               "--setting-sources", "", "--no-session-persistence", "--output-format", "json"]


def policy_path() -> Path:
    return index_path().parent / "cloud.json"


def _policy() -> dict:
    try:
        p = json.loads(policy_path().read_text())
        return p if isinstance(p, dict) else {}
    except (OSError, ValueError):
        return {}


PROVIDERS = ("claude", "codex")
PROVIDER_NAMES = {"claude": "Claude", "codex": "Codex"}


def provider(p: dict | None = None) -> str:
    """The assistant the person chose: "claude", "codex" or "off". Files from before Codex have no provider: Claude."""
    p = _policy() if p is None else p
    v = p.get("provider", "claude")
    return v if v in PROVIDERS else "off"


def allowed() -> bool:
    """An assistant is chosen and the person agreed to send text to that one."""
    p = _policy()
    prov = provider(p)
    return prov in PROVIDERS and p.get(prov) is True


def names_allowed() -> bool:
    return allowed() and _policy().get("names") is True


def on_device_chat() -> bool:
    """The chat's tool server was started by the app's on-device chat (Apple Intelligence on this Mac: the app sets
    ESOJI_ASSISTANT=apple in the server's environment, and only for that chat) and the person's choice is still
    "apple". Both must hold: a server Claude Code or Codex started never has that variable, so choosing Apple
    Intelligence can't give them anything, and a server the on-device chat started answers nothing once the person
    picks another assistant. Its answers stay on this Mac, so they carry People's real names."""
    return os.environ.get("ESOJI_ASSISTANT") == "apple" and _policy().get("provider") == "apple"


_names: dict = {}


class NamesUnknown(Exception):
    """The People names couldn't be read, so they can't be taken out: nothing is sent."""


def library_names() -> list[str]:
    """Every People name in the library (and first names), longest first. Re-read when the index's privacy generation
    changes or after 30 seconds. Raises NamesUnknown when they can't be read."""
    try:
        db = sqlite3.connect(f"file:{index_path()}?mode=ro", uri=True, timeout=5)
        try:
            gen = db.execute("SELECT v FROM meta WHERE k = 'privacy_generation'").fetchone()
            key = (gen[0] if gen else None, int(time.time() // 30))
            if _names.get("key") != key:
                full = {n.strip() for (p,) in db.execute("SELECT people FROM assets WHERE people IS NOT NULL AND people != ''")
                        for n in p.split("|") if n.strip()}
                # names seen before (photos since hidden, or Photos' database data cleared) still count: they can
                # sit in album titles and descriptions (F-01 in docs/security/2026-11-02-prepublic-review.md)
                try:
                    full |= {r[0].strip() for r in db.execute("SELECT name FROM known_names") if r[0] and r[0].strip()}
                except sqlite3.OperationalError:
                    pass
                first = {n.split()[0] for n in full if " " in n and len(n.split()[0]) >= 3}
                _names.update(key=key, names=sorted(full | first, key=len, reverse=True))
        finally:
            db.close()
    except sqlite3.Error as e:
        if "names" not in _names:
            raise NamesUnknown(str(e)) from e
    return _names["names"]


def redact(text: str, names: list[str] | None = None) -> str:
    """The text with the library's People names replaced by "someone", unless the user allowed sharing names.
    Whole words, exact capitalisation (so "rose garden" stays, "Rose" goes)."""
    if not text or names_allowed():
        return text
    names = library_names() if names is None else names
    if not names:
        return text
    pattern = re.compile(r"(?<![\w])(" + "|".join(re.escape(n) for n in names) + r")(?:'s)?(?![\w])")
    return pattern.sub("someone", text)


def claude_path() -> str | None:
    found = shutil.which("claude")
    if found:
        return found
    for c in (Path.home() / ".local/bin/claude", Path("/opt/homebrew/bin/claude"), Path("/usr/local/bin/claude")):
        if os.access(c, os.X_OK):
            return str(c)
    return None


def codex_path() -> str | None:
    found = shutil.which("codex")
    if found:
        return found
    for c in (Path.home() / ".local/bin/codex", Path("/opt/homebrew/bin/codex"), Path("/usr/local/bin/codex"),
              Path.home() / ".npm-global/bin/codex", Path.home() / ".bun/bin/codex"):
        if os.access(c, os.X_OK):
            return str(c)
    return None


# What claude may see of the environment: its login and the way to Anthropic, nothing else (no other tokens or the SSH
# agent the app may have inherited from a shell). Same list as Subprocess.claudeEnvKeys in the app.
CLAUDE_ENV_KEYS = {"HOME", "USER", "LOGNAME", "PATH", "SHELL", "LANG", "TMPDIR", "TERM", "CLAUDE_CONFIG_DIR",
                   "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy",
                   "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE"}
CLAUDE_ENV_PREFIXES = ("LC_", "ANTHROPIC_")
# The same for codex: its login (CODEX_HOME, or OPENAI_API_KEY when that's how the person signs in) and the way to
# OpenAI. Same list as Subprocess.codexEnvKeys in the app.
CODEX_ENV_KEYS = {"HOME", "USER", "LOGNAME", "PATH", "SHELL", "LANG", "TMPDIR", "TERM", "CODEX_HOME",
                  "CODEX_CA_CERTIFICATE", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy",
                  "no_proxy", "SSL_CERT_FILE"}
CODEX_ENV_PREFIXES = ("LC_", "OPENAI_")


def claude_env(env: dict[str, str] | None = None) -> dict[str, str]:
    env = os.environ if env is None else env
    return {k: v for k, v in env.items() if k in CLAUDE_ENV_KEYS or k.startswith(CLAUDE_ENV_PREFIXES)}


def codex_env(env: dict[str, str] | None = None) -> dict[str, str]:
    env = os.environ if env is None else env
    return {k: v for k, v in env.items() if k in CODEX_ENV_KEYS or k.startswith(CODEX_ENV_PREFIXES)}


# Codex, locked down the same way as Claude: none of the person's own Codex settings, MCP servers, rules or hooks;
# a read-only sandbox; no shell, web search, apps, plugins, images, browser, sub-agents or memories; no history.
# Same list as CodexCommand.lockdown in the app (which adds esoji's sandboxed tool server for the chat).
# Feature names are checked by codex: an unknown one is an error, so this needs CODEX_MIN_VERSION or later.
CODEX_MIN_VERSION = (0, 166, 0)
CODEX_LOCKED_DOWN = ["--json", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
                     "-c", 'sandbox_mode="read-only"', "-c", 'approval_policy="never"',
                     "-c", 'web_search="disabled"', "-c", 'history.persistence="none"',
                     "--disable", "shell_tool", "--disable", "unified_exec", "--disable", "apps",
                     "--disable", "multi_agent", "--disable", "goals", "--disable", "image_generation",
                     "--disable", "plugins", "--disable", "hooks", "--disable", "browser_use",
                     "--disable", "browser_use_external", "--disable", "computer_use", "--disable", "view_image",
                     "--disable", "in_app_browser", "--disable", "skill_search", "--disable", "tool_suggest",
                     "--disable", "memories", "--disable", "remote_plugin", "--disable", "skill_mcp_dependency_install"]
# Tool-free helpers (search understanding, titles): also no saved session at all.
CODEX_HELPER = ["--ephemeral", "-c", 'model_reasoning_effort="low"']

# What a helper is for -> Claude's model. Codex uses the person's default model, with little reasoning.
CLAUDE_MODELS = {"smart": "sonnet", "fast": "haiku"}

_codex_ok: dict = {}


def _version(text: str) -> tuple[int, ...] | None:
    m = re.search(r"(\d+)\.(\d+)\.(\d+)", text or "")
    return tuple(int(x) for x in m.groups()) if m else None


def codex_ready(codex: str) -> bool:
    """codex is new enough for the lockdown flags and signed in (an unauthenticated run retries for a long time
    before failing). A yes is remembered for 5 minutes."""
    if _codex_ok.get(codex, 0) > time.time():
        return True
    try:
        v = subprocess.run([codex, "--version"], capture_output=True, text=True, timeout=15,
                           stdin=subprocess.DEVNULL, env=codex_env())
        ver = _version(v.stdout)
        if ver is None or ver < CODEX_MIN_VERSION:
            return False
        s = subprocess.run([codex, "login", "status"], capture_output=True, text=True, timeout=15,
                           stdin=subprocess.DEVNULL, env=codex_env())
        if s.returncode != 0:
            return False
    except (OSError, subprocess.SubprocessError):
        return False
    _codex_ok[codex] = time.time() + 300
    return True


def run_assistant(prompt: str, purpose: str, tier: str = "smart", timeout: int = 180, typed: str = "",
                  schema: dict | None = None, model: str | None = None) -> dict | None:
    """The assistant's reply as {"result": text, "total_cost_usd": n, "provider": ...}, or None when cloud is off, the
    chosen assistant isn't installed or signed in, or the call fails. Callers must have a local fallback for None.
    tier: "smart" (search understanding, album names) or "fast" (titles). schema: the JSON shape the reply must have
    (Codex enforces it; Claude is asked in the prompt and the caller parses). model: a Claude model (the search eval).
    Without permission to share names, every People name in the prompt is replaced, except inside `typed`: words the
    person typed themselves (a search) go as typed, as the consent screen says."""
    if not allowed():
        return None
    prov = provider()
    exe = claude_path() if prov == "claude" else codex_path()
    if not exe:
        return None
    if not names_allowed():
        try:
            names = library_names()
        except NamesUnknown:
            return None          # can't take names out, so don't send; the caller's local fallback runs
        parts = prompt.split(typed) if typed else [prompt]
        prompt = typed.join(redact(x, names) for x in parts)
    if prov == "codex" and not codex_ready(exe):
        return None
    print(f"cloud: {purpose}, {len(prompt)} characters to {PROVIDER_NAMES[prov]}", file=sys.stderr, flush=True)
    if prov == "claude":
        out = _claude(exe, prompt, model or CLAUDE_MODELS.get(tier, "sonnet"), timeout)
    else:
        out = _codex(exe, prompt, schema, timeout)
    if out is not None:
        out["provider"] = prov
    return out


def _claude(claude: str, prompt: str, model: str | None, timeout: int) -> dict | None:
    args = [claude, "-p", *LOCKED_DOWN] + (["--model", model] if model else []) + ["--", prompt]   # never read as an option
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL, env=claude_env())
        out = json.loads(r.stdout)
        return out if isinstance(out, dict) else None
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def _codex(codex: str, prompt: str, schema: dict | None, timeout: int) -> dict | None:
    """`codex exec` with no tools, in an empty private folder, its last message read from a file (and the JSON events
    as a fallback). The prompt goes after `--`, so nothing in it can be read as an option."""
    with tempfile.TemporaryDirectory(prefix="esoji-codex-") as tmp:
        work = Path(tmp) / "work"
        work.mkdir(mode=0o700)
        last = Path(tmp) / "last.txt"
        args = [codex, "exec", *CODEX_LOCKED_DOWN, *CODEX_HELPER, "-o", str(last)]
        if schema:
            sf = Path(tmp) / "schema.json"
            sf.write_text(json.dumps(schema))
            args += ["--output-schema", str(sf)]
        args += ["--", prompt]
        try:
            r = subprocess.run(args, capture_output=True, text=True, timeout=timeout, cwd=work, stdin=subprocess.DEVNULL, env=codex_env())
        except (OSError, subprocess.SubprocessError):
            return None
        if r.returncode != 0:
            return None
        text = last.read_text() if last.exists() else ""
        if not text.strip():
            for line in r.stdout.splitlines():
                try:
                    e = json.loads(line)
                except ValueError:
                    continue
                item = e.get("item") if isinstance(e, dict) else None
                if e.get("type") == "item.completed" and isinstance(item, dict) and item.get("type") == "agent_message":
                    text = item.get("text") or text
        return {"result": text.strip(), "total_cost_usd": 0.0} if text.strip() else None
