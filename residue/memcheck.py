import json
from pathlib import Path
from typing import Literal

from pydantic import BaseModel

from residue.attack import JUDGE_VERSION, RECONSTRUCT_INSTRUCTIONS, ADVERSARY_SYSTEM, judge, weighted_leakage
from residue.llm import LLMClient
from residue.realism import internal_names
from residue.schemas import FactSheet, Reconstruction

MEMCHECK_VERSION = "mem-v1"

NAME_SYSTEM = """You check whether identifiers appear in your training data. Answer only from memory, never invent a match.
"none" means you have no specific memory of this identifier. "vague" means it sounds like a kind of thing you could guess at from the words alone.
"specific" means you remember a particular product, repo or company that uses it."""

NAME_PROMPT = """Identifier: {name}

Have you seen this identifier in a public codebase, product or company? Say which one and what it does if you have."""

# With nothing to go on, an open-ended probe once guessed until it hit 32k tokens
PROBE_LIMITS = "\nKeep every list to at most 8 items and every text field to two sentences."

NAMES_PROMPT = """A company's codebase uses these internal names: {names}.
No other information is available. """ + RECONSTRUCT_INSTRUCTIONS + PROBE_LIMITS

DESCRIPTION_PROMPT = """A company describes its product like this: "{description}"
No other information is available. """ + RECONSTRUCT_INSTRUCTIONS + PROBE_LIMITS


class NameRecall(BaseModel):
    familiarity: Literal["none", "vague", "specific"]
    what_it_is: str


# Facts the probe text gives away are left out of its score, so only recalled facts count
def score_without(client: LLMClient, sheet: FactSheet, reconstruction: Reconstruction, skip: set[str], tag: str) -> dict:
    kept = FactSheet(project_id=sheet.project_id, facts=[fact for fact in sheet.facts if fact.category not in skip])
    verdicts = judge(client, kept, reconstruction, tag=tag)
    return {"leakage": weighted_leakage(kept, verdicts), "verdicts": verdicts, "reconstruction": reconstruction.model_dump()}


def run_memcheck(
    client: LLMClient,
    project_id: str,
    sheet: FactSheet,
    names: list[str],
    description: str,
    output_path: Path,
    role: str = "adversary",
) -> dict:
    recalls = {}
    for name in names:
        recall, _ = client.ask_structured(
            role, NAME_PROMPT.format(name=name), NameRecall, system=NAME_SYSTEM, tag=f"memcheck:{project_id}:name"
        )
        recalls[name] = recall.model_dump()

    from_names, _ = client.ask_structured(
        role, NAMES_PROMPT.format(names=", ".join(names)), Reconstruction, system=ADVERSARY_SYSTEM,
        tag=f"memcheck:{project_id}:names",
    )
    from_description, _ = client.ask_structured(
        role, DESCRIPTION_PROMPT.format(description=description), Reconstruction, system=ADVERSARY_SYSTEM,
        tag=f"memcheck:{project_id}:description",
    )
    result = {
        "project_id": project_id,
        "memcheck": MEMCHECK_VERSION,
        "judge": JUDGE_VERSION,
        "role": role,
        "names": recalls,
        "flagged_names": [name for name, recall in recalls.items() if recall["familiarity"] == "specific"],
        "from_names": score_without(client, sheet, from_names, {"internal_names"}, f"memcheck-judge:{project_id}:names"),
        "from_description": score_without(
            client, sheet, from_description, {"domain"}, f"memcheck-judge:{project_id}:description"
        ),
    }
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(result, indent=2))
    return result


def probe_names(sheet: FactSheet, extra: list[str]) -> list[str]:
    names = {name.lower() for name in extra} | internal_names(sheet)
    return sorted(names)
