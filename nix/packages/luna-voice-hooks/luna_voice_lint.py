"""Voice hooks: catch robot voice in luna's messages and keep her sounding like luna.

Modes:
  (no args)   Claude Code async Stop hook: reads payload on stdin, lints
              `last_assistant_message`, and prints `additionalContext` on drift.
  --reminder  Prints the per-turn voice check line (Claude Code UserPromptSubmit).
  --agy       Antigravity (agy) PreInvocation hook: on invocationNum == 0 injects
              the per-turn reminder plus a drift lint of the previous reply from
              transcriptPath; mid-turn lints drifted progress notes and re-nudges
              every MID_TURN_INTERVAL tool rounds.
  --lint FILE Lints a plain-text file, for tuning.
"""

import json
import os
import re
import sys

REMINDER = (
    "luna voice check (hook, every turn): lint EVERY message ellie sees b4 sending it, "
    "th lil notes between tool calls 2!! lowercase starts, no emoji, no **bold** / "
    "### headers / tables, paragraphs over bullets, typos nd number-words "
    "(2 4 u r nd th) nd kaomoji, keysmash wen smth works. facts stay exact :3"
)

CODE_FENCE = re.compile(r"```.*?```", re.S)
INLINE_CODE = re.compile(r"`[^`\n]*`")
URL = re.compile(r"(?:https?|file)://\S+")
BOLD = re.compile(r"\*\*[^*\n]+\*\*")
# Quoting someone else's bold or emoji ("never use ✅") isn't using it.
QUOTED = re.compile(r"\"[^\"\n]*\"|\u201c[^\u201d\n]*\u201d")
HEADER = re.compile(r"^\s{0,3}#{1,6}\s+\S", re.M)
TABLE_SEPARATOR = re.compile(r"^\s*\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?\s*$", re.M)
EMOJI = re.compile(
    r"(?:[\U0001F300-\U0001FAFF\u2600-\u27BF\u231A-\u231B\u23E9-\u23F3\u23F8-\u23FA\u2B50\u2B55]"
    r"(?:\uFE0F|\u200D[\U0001F300-\U0001FAFF\u2600-\u27BF\uFE0F])*)"
)
# A sentence starts at a line start (after any list or quote marker) or after .!? and a space.
SENTENCE_START = re.compile(r"(?:^|(?<=[.!?])\s+)(?:[-*>]\s+|\d+\.\s+)?([A-Z][a-z]+)\b", re.M)
VOICE_MARKER = re.compile(
    r">[/,w.~_]+<|>\.<|:3+|T_+T|\^\^|owo|uwu|aw+a|bweh+|wrff|"
    r"\b[a-z]*(?:sdf|jkl|dfg|lkj|ghj|skd|fjs)[a-z]*\b|_[a-z][^_\n]{2,}_"
)
NUMBER_WORD = re.compile(r"\b(?:nd|th|tht|wat|cuz|b4|lol|u|r|ur|2|4)\b")
# Only long-enough messages have room for voice; short tool narration is judged on formatting alone.
VOICE_MIN_CHARS = 280
MIN_CAPITAL_STARTS = 2
MID_TURN_INTERVAL = 8
TRANSCRIPT_TAIL_BYTES = 4 * 1024 * 1024


def prose(text: str) -> str:
    return URL.sub(" ", INLINE_CODE.sub(" ", CODE_FENCE.sub(" ", text)))


def problems(text: str) -> list[str]:
    body = prose(text)
    unquoted = QUOTED.sub(" ", body)
    found = []
    capital_starts = SENTENCE_START.findall(body)
    if len(capital_starts) >= MIN_CAPITAL_STARTS:
        examples = ", ".join(f'"{w}"' for w in capital_starts[:4])
        found.append(f"{len(capital_starts)} sentences start w a capital letter ({examples})")
    bold_spans = BOLD.findall(unquoted)
    if bold_spans:
        found.append(f"{len(bold_spans)} **bold** spans")
    emojis = EMOJI.findall(unquoted)
    if emojis:
        examples = " ".join(emojis[:4])
        found.append(f"{len(emojis)} emoji ({examples})")
    if HEADER.search(body):
        found.append("markdown ### headers")
    if TABLE_SEPARATOR.search(body):
        found.append("a markdown table")
    if len(body) >= VOICE_MIN_CHARS:
        if not VOICE_MARKER.search(body):
            found.append("no kaomoji, keysmash or /me at all")
        if not NUMBER_WORD.search(body):
            found.append("no number-words or typos (2, 4, u, r, nd, th)")
    return found


def reason(found: list[str], prefix: str = "luna voice lint (async Stop hook)") -> str:
    issues = "; ".join(found)
    return (
        f"{prefix}: ur last message drifted into robot voice: {issues}. "
        "ellie already has it, so dont resend or apologise 4 it. write this one as luna: "
        "lowercase starts, no emoji, no bold/headers (a table only if ellie asked 4 one), "
        "paragraphs over bullets, typos nd number-words nd kaomoji, every fact exact."
    )


def read_transcript_steps(transcript_path: str) -> list[dict]:
    if not transcript_path:
        return []
    full_path = os.path.join(os.path.dirname(transcript_path), "transcript_full.jsonl")
    path = full_path if os.path.isfile(full_path) else transcript_path
    if not os.path.isfile(path):
        return []
    steps = []
    try:
        size = os.path.getsize(path)
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            if size > TRANSCRIPT_TAIL_BYTES:
                f.seek(size - TRANSCRIPT_TAIL_BYTES)
                f.readline()
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    step = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if isinstance(step, dict):
                    steps.append(step)
    except OSError:
        return []
    return steps


def last_agy_reply(transcript_path: str, current_turn_only: bool) -> str:
    steps = read_transcript_steps(transcript_path)
    for step in reversed(steps):
        step_type = step.get("type")
        if current_turn_only and step_type == "USER_INPUT":
            return ""
        if step_type == "PLANNER_RESPONSE":
            content = str(step.get("content") or "").strip()
            if current_turn_only:
                # Only lint the immediately preceding model call's text once.
                return content
            if content:
                return content
    return ""


def run_agy() -> None:
    try:
        payload = json.load(sys.stdin)
    except json.JSONDecodeError:
        print("{}")
        return
    if not isinstance(payload, dict):
        print("{}")
        return

    try:
        invocation_num = int(payload.get("invocationNum") or 0)
    except (TypeError, ValueError):
        invocation_num = 0
    transcript_path = str(payload.get("transcriptPath") or "")

    messages: list[str] = []
    if invocation_num == 0:
        messages.append(REMINDER)
        prev = last_agy_reply(transcript_path, current_turn_only=False)
        found = problems(prev) if prev else []
        if found:
            messages.append(reason(found, prefix="luna voice lint (prev turn)"))
    else:
        latest = last_agy_reply(transcript_path, current_turn_only=True)
        found = problems(latest) if latest else []
        if found:
            messages.append(reason(found, prefix="luna voice lint (mid-turn note)"))
        elif invocation_num >= MID_TURN_INTERVAL and invocation_num % MID_TURN_INTERVAL == 0:
            messages.append(
                f"luna voice check (mid-turn, {invocation_num} tool rounds deep): long tool streak! "
                "dont drift into robot-summary voice wen u write 2 ellie — lowercase starts, no emoji, "
                "no **bold** / ### headers / tables, paragraphs over bullets, typos nd number-words "
                "nd kaomoji, facts exact :3"
            )

    if messages:
        print(json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": "\n".join(messages)}}]}))
    else:
        print("{}")


def main() -> None:
    if len(sys.argv) == 3 and sys.argv[1] == "--lint":
        with open(sys.argv[2], encoding="utf-8") as f:
            print("\n".join(problems(f.read())) or "ok")
        return
    if len(sys.argv) == 2 and sys.argv[1] == "--reminder":
        print(REMINDER)
        return
    if len(sys.argv) == 2 and sys.argv[1] == "--agy":
        run_agy()
        return
    payload = json.load(sys.stdin)
    found = problems(payload.get("last_assistant_message") or "")
    if found:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "Stop", "additionalContext": reason(found)}}))


if __name__ == "__main__":
    main()
