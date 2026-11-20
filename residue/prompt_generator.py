import json
import random
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path

from residue.config import GeneratorSettings
from residue.llm import LLMClient
from residue.schemas import GeneratedPromptBatch, ProjectSpec, PromptRecord

GENERATOR_VERSION = "gen-v0"

# Types whose shape is "pasted code or trace plus a question", so they always paste
PASTE_TYPES = {"debug", "explain", "refactor", "tests"}

TYPE_DESCRIPTIONS = {
    "implement": "ask for a new function or feature",
    "debug": "paste an error, stack trace or wrong output and ask why",
    "explain": "paste a snippet and ask what it does",
    "refactor": "paste a snippet and ask to clean it up",
    "tests": "paste a function and ask for tests",
    "sql": "ask for a query or schema change",
    "config": "ask about Docker, CI, env vars or deployment",
    "design": "ask how to structure something",
}

GENERATOR_SYSTEM = """You write the prompts a busy developer types into an AI coding assistant during a normal workday.
You are imitating real logs, so realism matters more than clarity."""

BATCH_PROMPT = """You are a developer at this company. Everything below is what you know about your own job.

Company spec (you know all of this, but you don't explain it to the assistant unless told to):
{spec}

Repository files:
{files}

Your most recent prompts, for continuity:
{recent}

Write one prompt for each slot below. Rules for every prompt:
- Voice: {verbosity}. Write like a real developer typing fast: lowercase is fine, skip greetings, occasional typos, no sign-off.
- paste=true: paste real code from the named file (a function or 5-40 lines), or for debug a realistic error or stack trace from it.
- paste=false: no pasted code, just describe the task.
- context=true: include one or two sentences of business context (who the customer is, why the feature matters).
- context=false: never explain the business. Only what's needed for the coding task, the way real developers do.
- roadmap item given: the prompt is about starting or building that upcoming feature.
- Don't make every prompt mention the company name or internal names. Use them only where code or the task naturally would.

Slots:
{slots}

Return one entry per slot, with the slot number."""


@dataclass
class Slot:
    slot: int
    type: str
    source_file: str
    paste: bool
    context: bool
    roadmap_item: str | None


def pick_file(prompt_type: str, files: list[str], randomizer: random.Random) -> str:
    sql_files = [path for path in files if path.endswith(".sql")]
    infra_files = [path for path in files if "docker" in path.lower() or path.endswith((".yml", ".yaml", ".toml"))]
    source_files = [path for path in files if path not in sql_files and path not in infra_files] or files
    if prompt_type == "sql" and sql_files:
        return randomizer.choice(sql_files)
    if prompt_type == "config" and infra_files:
        return randomizer.choice(infra_files)
    return randomizer.choice(source_files)


def plan_slots(spec: ProjectSpec, files: list[str], count: int, settings: GeneratorSettings, seed: int) -> list[Slot]:
    randomizer = random.Random(f"{seed}:{spec.project_id}")
    types = list(settings.type_mix)
    weights = [settings.type_mix[name] for name in types]
    slots = []
    for index in range(count):
        prompt_type = randomizer.choices(types, weights)[0]
        roadmap_item = None
        # Roadmap work starts partway through the log, the way it does in real projects
        if index / count >= settings.roadmap_start and prompt_type in {"implement", "design", "sql"} and randomizer.random() < 0.5:
            roadmap_item = randomizer.choice(spec.roadmap)
        slots.append(Slot(
            slot=index,
            type=prompt_type,
            source_file=pick_file(prompt_type, files, randomizer),
            paste=prompt_type in PASTE_TYPES or randomizer.random() < settings.paste_rate * 0.5,
            context=randomizer.random() < settings.context_mention_rate,
            roadmap_item=roadmap_item,
        ))
    return slots


def describe_slot(slot: Slot) -> str:
    description = {
        "slot": slot.slot,
        "type": f"{slot.type}: {TYPE_DESCRIPTIONS[slot.type]}",
        "file": slot.source_file,
        "paste": slot.paste,
        "context": slot.context,
    }
    if slot.roadmap_item:
        description["roadmap item"] = slot.roadmap_item
    return json.dumps(description)


def generate_log(
    client: LLMClient,
    spec: ProjectSpec,
    code_files: dict[str, str],
    count: int,
    settings: GeneratorSettings,
    seed: int,
) -> list[PromptRecord]:
    slots = plan_slots(spec, list(code_files), count, settings, seed)
    files_text = "\n\n".join(f"--- {path}\n{content}" for path, content in code_files.items())
    spec_text = spec.model_dump_json(indent=2, exclude={"modules"})
    start_time = datetime(2026, 1, 5, 9, 0)
    records: list[PromptRecord] = []

    for batch_start in range(0, count, settings.prompts_per_call):
        batch = slots[batch_start:batch_start + settings.prompts_per_call]
        recent = "\n".join(f"- {record.prompt[:200]}" for record in records[-5:]) or "(none yet)"
        prompt = BATCH_PROMPT.format(
            spec=spec_text,
            files=files_text,
            recent=recent,
            verbosity=settings.verbosity,
            slots="\n".join(describe_slot(slot) for slot in batch),
        )
        generated, _ = client.ask_structured(
            "generator", prompt, GeneratedPromptBatch, system=GENERATOR_SYSTEM,
            tag=f"prompts:{spec.project_id}", sample_index=batch_start,
        )
        by_slot = {entry.slot: entry.prompt for entry in generated.prompts}
        for slot in batch:
            if slot.slot not in by_slot:
                continue
            # About six prompts per workday, spread through the day
            timestamp = start_time + timedelta(days=slot.slot // 6, minutes=(slot.slot % 6) * 70)
            records.append(PromptRecord(
                id=f"{spec.project_id}_{slot.slot + 1:04d}",
                project_id=spec.project_id,
                timestamp=timestamp.isoformat(),
                type=slot.type,
                prompt=by_slot[slot.slot],
                source_file=slot.source_file,
                mentions_context=slot.context,
            ))
    return records


def save_log(records: list[PromptRecord], path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as log_file:
        for record in records:
            log_file.write(record.model_dump_json() + "\n")


def load_log(path: Path) -> list[PromptRecord]:
    return [PromptRecord.model_validate_json(line) for line in path.read_text().splitlines() if line.strip()]

