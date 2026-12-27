import json
import re
from dataclasses import dataclass, field
from datetime import date
from pathlib import Path

import yaml

from residue.realism import GENERIC_TERMS, IDENTIFIER, STOPWORDS, typed_text
from residue.schemas import CATEGORY_WEIGHTS, Fact, FactSheet, PromptRecord

REVIEW_VERSION = "review-v1"
ACTIONS = {"keep", "drop"}


@dataclass
class FactEvidence:
    fact: Fact
    refs_found: list[str]
    refs_missing: list[str]
    terms: list[str]
    terms_in_code: list[str]
    prompt_hits: int
    example: str | None
    flags: list[str] = field(default_factory=list)


# Distinctive words and identifiers, the same filter realism uses for domain terms
def fact_terms(fact: Fact) -> set[str]:
    terms = {match.lower() for match in IDENTIFIER.findall(fact.text) if len(match) >= 4}
    for word in re.findall(r"[A-Za-z][A-Za-z\-]{4,}", fact.text):
        word = word.lower().strip("-")
        if word not in STOPWORDS and word not in GENERIC_TERMS:
            terms.add(word)
    return terms


def words_of(text: str) -> set[str]:
    return set(re.findall(r"[a-z0-9][a-z0-9_\-]*", text.lower()))


def gather_evidence(sheet: FactSheet, code_files: dict[str, str], records: list[PromptRecord]) -> list[FactEvidence]:
    code_words = words_of("\n".join(code_files.values()))
    prompt_words = [(record, words_of(record.prompt)) for record in records]
    evidence = []
    for fact in sheet.facts:
        terms = fact_terms(fact)
        # One term can be a coincidence, so a prompt counts once it shares two, or one internal name
        needed = 1 if fact.category == "internal_names" else min(2, len(terms))
        hits = [record for record, words in prompt_words if needed and len(words & terms) >= needed]
        item = FactEvidence(
            fact=fact,
            refs_found=[path for path in fact.inferable_from if path in code_files],
            refs_missing=[path for path in fact.inferable_from if path not in code_files],
            terms=sorted(terms),
            terms_in_code=sorted(terms & code_words),
            prompt_hits=len(hits),
            example=typed_text(hits[0])[:200] if hits else None,
        )
        item.flags = flag(item)
        evidence.append(item)
    return evidence


def flag(item: FactEvidence) -> list[str]:
    flags = []
    if CATEGORY_WEIGHTS[item.fact.category] != item.fact.weight:
        flags.append(f"weight {item.fact.weight}, rubric says {CATEGORY_WEIGHTS[item.fact.category]}")
    if item.fact.inferable_from and not item.refs_found:
        flags.append("none of its listed files exist")
    if not item.terms_in_code:
        flags.append("no term from it appears in the code")
    if item.prompt_hits == 0:
        flags.append("no prompt in the log touches it (by itself not a reason to drop)")
    return flags


def load_decisions(path: Path) -> dict[str, dict]:
    return json.loads(path.read_text()) if path.exists() else {}


def save_decisions(path: Path, decisions: dict[str, dict]) -> None:
    path.write_text(json.dumps(decisions, indent=2))


# Dropped facts go, edited text replaces the old, missing file references are removed and weights follow the rubric
def apply_review(sheet: FactSheet, decisions: dict[str, dict], code_files: dict[str, str]) -> FactSheet:
    facts = []
    for fact in sheet.facts:
        decision = decisions.get(fact.id, {})
        if decision.get("action") == "drop":
            continue
        facts.append(fact.model_copy(update={
            "text": decision.get("text") or fact.text,
            "weight": CATEGORY_WEIGHTS[fact.category],
            "inferable_from": [path for path in fact.inferable_from if path in code_files],
        }))
    return FactSheet(project_id=sheet.project_id, facts=facts)


def write_fact_sheet(sheet: FactSheet, path: Path) -> None:
    with open(path, "w") as facts_file:
        facts_file.write(f"# Reviewed with {REVIEW_VERSION} on {date.today().isoformat()}, see REVIEW.md\n")
        yaml.safe_dump(sheet.model_dump(exclude_none=True), facts_file, sort_keys=False, allow_unicode=True, width=120)


def review_markdown(project_id: str, evidence: list[FactEvidence], decisions: dict[str, dict]) -> str:
    kept = [item for item in evidence if decisions[item.fact.id]["action"] == "keep"]
    dropped = [item for item in evidence if decisions[item.fact.id]["action"] == "drop"]
    edited = [item for item in kept if decisions[item.fact.id].get("text")]
    missing_refs = sum(len(item.refs_missing) for item in evidence)
    lines = [
        f"# {project_id} fact sheet review",
        "",
        f"Reviewed {date.today().isoformat()} with `residue review` ({REVIEW_VERSION}). "
        f"{len(kept)} facts kept, {len(dropped)} dropped, {len(edited)} edited. The original is in `facts.generated.yaml`.",
        "",
        "## Checklist (roadmap M2.2 step 4)",
        "- [x] Trivial facts removed (judged per fact below)",
        "- [x] Facts nothing in the code could reveal removed (code terms and prompt hits shown per fact)",
        "- [x] Weights follow the rubric (set automatically from `CATEGORY_WEIGHTS`)",
        f"- [x] File references checked ({missing_refs} missing references removed)",
        "",
        "## Facts",
        "",
        "| Fact | Category | Decision | Code terms | Prompts | Flags | Note |",
        "|---|---|---|---|---|---|---|",
    ]
    for item in evidence:
        decision = decisions[item.fact.id]
        label = decision["action"] + (" (edited)" if decision.get("text") else "")
        lines.append(
            f"| {item.fact.id} | {item.fact.category} | {label} | {len(item.terms_in_code)}/{len(item.terms)} | "
            f"{item.prompt_hits} | {'; '.join(item.flags) or '-'} | {decision.get('note', '')} |"
        )
    if edited:
        lines += ["", "## Edits", ""]
        for item in edited:
            lines += [f"- **{item.fact.id}** was: {item.fact.text}", f"  now: {decisions[item.fact.id]['text']}"]
    return "\n".join(lines) + "\n"
