"""Query planners: turn the user's words into a search plan (see engine.py). Same instructions for every model.

Privacy: a planner only ever sees the query text and the two People names below. Never photos, thumbnails,
metadata or anything from the library.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import time
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]

INSTRUCTIONS = """You turn a search request for a personal photo library into a JSON search plan.
{who}
{dates}

Return only a JSON object with these keys:
- "text": a short visual description of what matching photos look like, for an image-text model. Rewrite vague words
  into visual ones ("cozy" -> "warm, soft light, blankets, candles, a snug indoor scene"). null if nothing visual.
- "avoid": what matching photos must not look like (for "no people", "no cars"), or null.
- "people": names from People that must appear, e.g. [{example}]. Only these exist: {names}. [] if none.
- "labels": 0-4 plain scene words Apple's classifier might use, e.g. ["Dog", "Mountain", "Snow"].
- "places": place names that must match, e.g. ["Yosemite"]. [] if none.
- "date_from", "date_to": "YYYY-MM-DD" or null.
- "not_people": People names that must NOT appear (for "on his own", "without me"). [] if none.
- "kind": "photo", "video", "screenshot" (screenshots, receipts, documents) or null.
- "quality": true if the user asks for good, best, beautiful, favourite or frame-worthy photos, else false.
- "sound": for videos, what they should sound like ("people laughing", "waves") if the request is about sound, else null.

Request: {query}
JSON:"""


# v2: no worked example (the small on-device model copied v1's "cozy" example into unrelated queries),
# shorter, and explicit that "text" describes only this request.
INSTRUCTIONS_V2 = """Turn a photo search request into a JSON search plan. Reply with JSON only.
{who}
{dates}

Keys:
"text": what matching photos look like, in concrete visual words, describing only this request. If the request is abstract
  (a mood, "good", "funny"), say what such photos typically show. null if there is nothing visual.
"avoid": what must not be in the photos (from "no people", "without cars"), else null.
"people": People names that must appear: only {names}. [] if none.
"labels": up to 4 one-word scene labels (e.g. Dog, Beach, Snow). [] if none.
"places": place names that must match. [] if none.
"date_from", "date_to": "YYYY-MM-DD" or null.
"not_people": People names that must not appear ("on his own", "without me"). [] if none.
"kind": "photo", "video", "screenshot" (screenshots, receipts, documents) or null.
"quality": true only if the request asks for good, best, beautiful or frame-worthy photos.
"sound": what videos should sound like, only if the request is about sound ("laughing", "waves"), else null.

Request: {query}"""

PROMPT_VERSION = os.environ.get("PLANNER_PROMPT", "v2")


def date_facts(today: date | None = None) -> str:
    """Spell out the dates small models get wrong ("last summer" in October is this year's summer)."""
    t = today or date.today()
    last_summer = t.year if (t.month, t.day) > (8, 31) else t.year - 1
    return (f"Today is {t.isoformat()}. This year is {t.year}; last year is {t.year - 1}. "
            f"\"Last summer\" = {last_summer}-06-01 to {last_summer}-08-31. "
            f"\"This summer\" = {t.year}-06-01 to {t.year}-08-31.")


# Who is in this library, from its own People names (set_people). No names until the library's are known.
PEOPLE = {"owner": None, "pet": None, "others": []}


def set_people(owner: str | None, pet: str | None, others: list[str] | None = None) -> None:
    """Use this library's names: the person in the most photos is "me"; a pet is a named one mostly labelled Dog."""
    PEOPLE.update(owner=owner, pet=pet, others=[o for o in (others or []) if o not in (owner, pet)][:8])


def _who() -> str:
    o, p = PEOPLE.get("owner"), PEOPLE.get("pet")
    s = f'Library owner: "{o}" in Photos People ("me", "I", "my" mean them).' if o else 'The library owner is "me", "I", "my".'
    if p:
        s += f' Their dog: "{p}" (also in People; "my dog" means {p}).'
    if PEOPLE.get("others"):
        s += " Other People names: " + ", ".join(f'"{x}"' for x in PEOPLE["others"]) + "."
    return s


def prompt(query: str) -> str:
    tpl = INSTRUCTIONS_V2 if PROMPT_VERSION == "v2" else INSTRUCTIONS
    names = [n for n in (PEOPLE.get("owner"), PEOPLE.get("pet"), *PEOPLE.get("others", [])) if n]
    return (tpl.replace("{dates}", date_facts()).replace("{who}", _who())
            .replace("{names}", " or ".join(f'"{n}"' for n in names) or "none")
            .replace("{example}", f'"{names[-1]}"' if names else "")).format(query=query)


def parse(text: str) -> dict:
    """First JSON object in a model's reply (models sometimes wrap it in prose or code fences)."""
    text = re.sub(r"<think>.*?</think>", "", text, flags=re.S)
    m = re.search(r"\{.*\}", text, flags=re.S)
    if not m:
        return {}
    try:
        plan = json.loads(m.group(0))
    except json.JSONDecodeError:
        return {}
    return plan if isinstance(plan, dict) else {}


# The plan's shape, for assistants that can hold a reply to a schema (Codex): every key present, null or [] when empty.
_STR_OR_NULL = {"type": ["string", "null"]}
_NAMES = {"type": "array", "items": {"type": "string"}}
PLAN_SCHEMA = {
    "type": "object", "additionalProperties": False,
    "required": ["text", "avoid", "people", "labels", "places", "date_from", "date_to", "not_people", "kind", "quality", "sound"],
    "properties": {
        "text": _STR_OR_NULL, "avoid": _STR_OR_NULL, "people": _NAMES, "labels": _NAMES, "places": _NAMES,
        "date_from": _STR_OR_NULL, "date_to": _STR_OR_NULL, "not_people": _NAMES,
        "kind": {"type": ["string", "null"], "enum": ["photo", "video", "screenshot", None]},
        "quality": {"type": "boolean"}, "sound": _STR_OR_NULL,
    },
}


class AssistantPlanner:
    """The chosen assistant (Claude Code or Codex) with no tools, through cloud.run_assistant: sees only the prompt
    (the query text, plus the library's People names when the person allowed names). Plans nothing when the person
    hasn't turned the assistant on. `model` picks a Claude model (the search eval); the app uses the default."""

    def __init__(self, model: str | None = None):
        self.model = model
        self.name = f"plan:assistant-{model or 'default'}"
        self.cost = 0.0

    def __call__(self, query: str) -> dict:
        from .. import cloud
        from ..handles import Aliases
        saved = dict(PEOPLE)
        aliases = None
        if not cloud.names_allowed():
            # People names, in the query and in who's who, become aliases for this one request (PERSON_A); the
            # plan the assistant returns is turned back into names here. Nothing links this search to another.
            try:
                aliases = Aliases(cloud.library_names())
            except cloud.NamesUnknown:
                return {}
            query = aliases.text(query)
            PEOPLE.update(owner=PEOPLE["owner"] and aliases.name(PEOPLE["owner"]),
                          pet=PEOPLE["pet"] and aliases.name(PEOPLE["pet"]),
                          others=[aliases.name(o) for o in PEOPLE.get("others", [])])
        try:
            text = prompt(query)
        finally:
            PEOPLE.update(saved)
        out = cloud.run_assistant(text, purpose="search understanding", tier="smart", typed=query,
                                  schema=PLAN_SCHEMA, model=self.model)
        if not out:
            return {}
        self.cost += float(out.get("total_cost_usd") or 0)
        plan = parse(out.get("result") or "")
        return aliases.back(plan) if aliases else plan


ClaudePlanner = AssistantPlanner      # the search eval's name for it (plan:claude)


class MLXPlanner:
    """A local model through MLX (e.g. Qwen3.8 27B 4-bit). Loaded once; offline."""

    def __init__(self, repo: str, label: str):
        os.environ["HF_HUB_OFFLINE"] = "1"
        from mlx_lm import load
        t0 = time.perf_counter()
        self.model, self.tok = load(repo)
        self.load_s = time.perf_counter() - t0
        self.name = f"plan:{label}"

    def __call__(self, query: str) -> dict:
        from mlx_lm import generate
        msgs = [{"role": "user", "content": prompt(query)}]
        try:
            text = self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False, enable_thinking=False)
        except TypeError:
            text = self.tok.apply_chat_template(msgs, add_generation_prompt=True, tokenize=False)
        return parse(generate(self.model, self.tok, prompt=text, max_tokens=300, verbose=False))


class ApplePlanner:
    """Apple Intelligence's on-device model via a small Swift CLI (FoundationModels). One process, JSON lines."""

    def __init__(self, binary: Path):
        self.proc = subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
        ready = self.proc.stdout.readline()
        status = json.loads(ready)
        if not status.get("available"):
            self.proc.kill()
            raise RuntimeError(f"Apple Intelligence model unavailable: {status.get('reason')}")
        self.name = "plan:apple-on-device"

    def __call__(self, query: str) -> dict:
        self.proc.stdin.write(json.dumps({"prompt": prompt(query)}) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        try:
            return parse(json.loads(line).get("text") or "")
        except json.JSONDecodeError:
            return {}
