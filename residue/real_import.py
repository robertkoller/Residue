import json
import re
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path

HISTORY_PATH = Path.home() / ".claude" / "history.jsonl"
# Large pastes are kept here by hash, and history.jsonl only stores the hash
PASTE_CACHE_PATH = Path.home() / ".claude" / "paste-cache"

# Only real secrets and personal details get redacted. Business context stays, since that's what's being measured
SECRET_PATTERNS: list[tuple[str, re.Pattern]] = [
    ("private_key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.DOTALL)),
    ("anthropic_key", re.compile(r"sk-ant-[A-Za-z0-9_\-]{20,}")),
    ("openai_key", re.compile(r"sk-(?:proj-)?[A-Za-z0-9_\-]{32,}")),
    ("stripe_key", re.compile(r"\b(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{16,}")),
    ("webhook_secret", re.compile(r"\bwhsec_[A-Za-z0-9]{16,}")),
    ("google_key", re.compile(r"\bAIza[0-9A-Za-z_\-]{35}")),
    ("github_token", re.compile(r"\b(?:ghp|gho|ghs|github_pat)_[A-Za-z0-9_]{20,}")),
    ("cloudflare_token", re.compile(r"(?i)(?:cf|cloudflare)[_\- ]?(?:api[_\- ]?)?token\W{0,3}[A-Za-z0-9_\-]{30,}")),
    ("jwt", re.compile(r"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}")),
    ("assigned_secret", re.compile(r"(?i)\b([A-Z0-9_]*(?:SECRET|TOKEN|PASSWORD|API_KEY)[A-Z0-9_]*\s*[=:]\s*)[\"']?([A-Za-z0-9_\-/+]{16,})[\"']?")),
    ("email", re.compile(r"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b")),
    ("phone", re.compile(r"(?<!\d)(?:\+1[ \-.]?)?\(?\d{3}\)?[ \-.]\d{3}[ \-.]\d{4}(?!\d)")),
]

# Product contact addresses are public business context, not personal data
KEEP_EMAILS = {"support@taidepool.com"}

PASTE_PLACEHOLDER = re.compile(r"\[Pasted text #(\d+)[^\]]*\]")


def redact(text: str, personal_names: list[str]) -> tuple[str, Counter]:
    counts: Counter = Counter()
    for kind, pattern in SECRET_PATTERNS:
        def replace(match: re.Match, kind: str = kind) -> str:
            if kind == "email" and match.group(0).lower() in KEEP_EMAILS:
                return match.group(0)
            counts[kind] += 1
            if kind == "assigned_secret":
                return f"{match.group(1)}[REDACTED_SECRET]"
            return f"[REDACTED_{kind.upper()}]"
        text = pattern.sub(replace, text)
    for name in personal_names:
        text, replaced = re.subn(re.escape(name), "USER", text, flags=re.IGNORECASE)
        if replaced:
            counts["personal_name"] += replaced
    return text, counts


def expand_pastes(display: str, pasted_contents: dict, paste_cache: Path = PASTE_CACHE_PATH) -> str:
    def replace(match: re.Match) -> str:
        paste = pasted_contents.get(match.group(1))
        if not paste or paste.get("type") != "text":
            return match.group(0)
        if paste.get("content"):
            return paste["content"]
        # The cache is pruned over time, so older pastes stay as the marker
        cached = paste_cache / f"{paste.get('contentHash', '')}.txt"
        if paste.get("contentHash") and cached.is_file():
            return cached.read_text()
        return match.group(0)
    return PASTE_PLACEHOLDER.sub(replace, display)


def import_history(
    project_directory: str,
    project_id: str,
    output_directory: Path,
    personal_names: list[str],
    history_path: Path = HISTORY_PATH,
    paste_cache: Path = PASTE_CACHE_PATH,
) -> dict:
    records = []
    skipped_commands = 0
    total_counts: Counter = Counter()
    redaction_log = []
    for line in history_path.read_text().splitlines():
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        if entry.get("project", "").rstrip("/") != project_directory.rstrip("/"):
            continue
        display = entry.get("display", "").strip()
        if not display or display.startswith("/"):
            skipped_commands += 1
            continue
        prompt = expand_pastes(display, entry.get("pastedContents") or {}, paste_cache)
        prompt, counts = redact(prompt, personal_names)
        record_id = f"{project_id}_{len(records) + 1:04d}"
        timestamp = datetime.fromtimestamp(entry["timestamp"] / 1000, tz=timezone.utc).isoformat()
        records.append({
            "id": record_id,
            "project_id": project_id,
            "timestamp": timestamp,
            "session_id": entry.get("sessionId"),
            "type": None,
            "prompt": prompt,
            "source_file": None,
            "mentions_context": None,
        })
        if counts:
            total_counts.update(counts)
            redaction_log.append({"id": record_id, "redactions": dict(counts)})

    records.sort(key=lambda record: record["timestamp"])
    output_directory.mkdir(parents=True, exist_ok=True)
    with open(output_directory / "prompts.jsonl", "w") as prompts_file:
        for record in records:
            prompts_file.write(json.dumps(record) + "\n")
    # The log names which prompts were redacted and why, never the secret itself
    with open(output_directory / "redactions.jsonl", "w") as log_file:
        for row in redaction_log:
            log_file.write(json.dumps(row) + "\n")
    return {
        "prompts": len(records),
        "skipped_commands": skipped_commands,
        "redacted_prompts": len(redaction_log),
        "redactions": dict(total_counts),
    }
