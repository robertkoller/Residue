import json
import math
import random
import statistics
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path

from residue.config import GeneratorSettings
from residue.llm import LLMClient, LLMError
from residue.schemas import GeneratedPromptBatch, ProjectSpec, PromptRecord

GENERATOR_VERSION = "gen-v1.1"
BATCH_ATTEMPTS = 3

# Types match the real Claude Code logs, where the assistant is an agent that reads the repo itself
TYPE_DESCRIPTIONS = {
    "change": "ask the agent to build, change or fix something, naming a file, screen or feature; sometimes two asks in one prompt",
    "debug": "report something broken: what you saw, an error line, or pasted terminal output, usually without a diagnosis",
    "question": "ask about the code, a concept, a tool or a decision",
    "ops": "a chore outside the code: git, docs, deploys, env vars, accounts, billing, dashboards, naming or copy",
    "followup": "a short reaction to the agent's last reply: approve, continue, pick an option, ask whats next, or say you did a step",
}

GENERATOR_SYSTEM = """You write the prompts a developer types into Claude Code, an AI agent that can read and edit their repo and run commands.
You are imitating real logs, so realism matters more than clarity."""

BATCH_PROMPT = """You are the developer at this company. Everything below is what you know about your own job.

Company spec (you know all of this, but you almost never explain it to the agent):
{spec}

Repository files (the agent can read these itself, so you rarely quote them):
{files}

Your earlier prompts. Never repeat a bug, request or question from this list:
{recent}

Write one prompt for each slot below, in order, as one continuous working session. Rules:
- Voice: {verbosity}. Type fast: lowercase is fine, missing apostrophes, typos, run-on sentences, no greetings, no sign-off.
- Hit the target length for typed text. Many prompts are under 10 words. Don't pad short ones.
- names_code=false: name no file, function, module, table or identifier at all. Say it in plain words ("the pdf export", "the sync thing", "the billing page").
- names_code=true: name one file, function or identifier from the repo.
- Never explain how the code works.
- Long prompts are long because you're telling what happened (what you clicked, what you saw, what you tried) or because of a paste. Never because of a list of requirements.
- At most two asks per prompt. No numbered or "first, second, finally" lists.
- Never tell the agent how to do it or how to check it: no "make sure tests pass", "add unit tests covering", "keep the signature clean", "handle edge cases".
- Be as vague as a busy person is: "it breaks", "the page doesnt load", "something is off with the export". Leave the diagnosis to the agent.
- Don't open with when or where you tested ("this morning", "this afternoon", "was testing on staging"). Just say what happened.
- No exact numbers, thresholds or versions unless they're in a paste. Say "too high", "a few hours", "the new firmware".
- Typos are real: about one prompt in three has a misspelled word, a doubled or swapped letter, or a missing space.
- paste=true: put the pasted material in "pasted" (terminal output, an error, a log or a short code snippet, 5-40 lines). "typed" is then a few words like "getting this:" or empty.
- paste=false: "pasted" is the empty string.
- context=true: mention a customer, the product or the business in passing, as part of the ask, the way someone does when it's on their mind. Never a full sentence of background.
- context=false: no business explanation and no business nouns (products, customers, sensors, batches, orders). Point at the thing the way you would on screen: "the export", "that page", "this endpoint", "it".
- roadmap item given: the prompt starts or continues work on that upcoming feature. Call it by a two or three word nickname ("the asn thing", "the spoilage predictor"), never by its full description, and leave out customer names.
- followup prompts react to the previous slot's prompt as if the agent had answered it.
- Don't use the company name unless it's natural (a domain, a bucket, a repo name).

Slots:
{slots}

Return one entry per slot, with the slot number."""


class PartialLog(LLMError):
    def __init__(self, message: str, records: list[PromptRecord]):
        super().__init__(message)
        self.records = records


@dataclass
class Slot:
    slot: int
    type: str
    source_file: str
    paste: bool
    context: bool
    roadmap_item: str | None
    target_chars: int
    names_code: bool


def pick_file(prompt_type: str, files: list[str], randomizer: random.Random) -> str:
    sql_files = [path for path in files if path.endswith(".sql")]
    infra_files = [path for path in files if "docker" in path.lower() or path.endswith((".yml", ".yaml", ".toml"))]
    source_files = [path for path in files if path not in sql_files and path not in infra_files] or files
    roll = randomizer.random()
    if prompt_type == "ops" and infra_files and roll < 0.6:
        return randomizer.choice(infra_files)
    if prompt_type in {"change", "question"} and sql_files and roll < 0.1:
        return randomizer.choice(sql_files)
    return randomizer.choice(source_files)


# Independent draws put the planned mix itself about 0.09 off target at 100 prompts, so counts are fixed and only the order is random
def allocate_types(type_mix: dict[str, float], count: int, randomizer: random.Random) -> list[str]:
    total = sum(type_mix.values())
    exact = {name: weight / total * count for name, weight in type_mix.items()}
    counts = {name: math.floor(value) for name, value in exact.items()}
    by_remainder = sorted(exact, key=lambda name: exact[name] - counts[name], reverse=True)
    for name in by_remainder[: count - sum(counts.values())]:
        counts[name] += 1
    types = [name for name, number in counts.items() for _ in range(number)]
    randomizer.shuffle(types)
    return types


# Picks round(sum of chances) slots, weighted by each slot's chance, so the total never drifts from the rate
def allocate_flags(chances: list[float], randomizer: random.Random) -> list[bool]:
    total = round(sum(chances))
    keys = [randomizer.random() ** (1 / chance) if chance > 0 else -1.0 for chance in chances]
    chosen = set(sorted(range(len(chances)), key=lambda index: keys[index], reverse=True)[:total])
    return [index in chosen for index in range(len(chances))]


# Evenly spaced quantiles of the log-normal in random order, so the length spread matches the fit at any count
def allocate_lengths(count: int, median: float, sigma: float, randomizer: random.Random) -> list[int]:
    normal = statistics.NormalDist()
    lengths = [round(median * math.exp(sigma * normal.inv_cdf((index + 0.5) / count))) for index in range(count)]
    randomizer.shuffle(lengths)
    return lengths


def plan_slots(spec: ProjectSpec, files: list[str], count: int, settings: GeneratorSettings, seed: int) -> list[Slot]:
    randomizer = random.Random(f"{seed}:{spec.project_id}")
    types = allocate_types(settings.type_mix, count, randomizer)
    lengths = allocate_lengths(count, settings.length_median_chars, settings.length_sigma, randomizer)
    # Pastes cluster in debugging, as they do in the real logs
    pastes = allocate_flags(
        [0.0 if kind == "followup" else settings.paste_rate * (3.0 if kind == "debug" else 0.6) for kind in types], randomizer
    )
    contexts = allocate_flags([0.0 if kind == "followup" else settings.context_mention_rate for kind in types], randomizer)
    names_code = allocate_flags([0.0 if kind == "followup" else settings.identifier_rate for kind in types], randomizer)
    # Roadmap work starts partway through the log, the way it does in real projects
    roadmap = allocate_flags(
        [settings.roadmap_rate if index / count >= settings.roadmap_start and kind in {"change", "question"} else 0.0
         for index, kind in enumerate(types)],
        randomizer,
    )
    slots = []
    for index, prompt_type in enumerate(types):
        roadmap_item = randomizer.choice(spec.roadmap) if roadmap[index] else None
        target_chars = min(lengths[index], 60) if prompt_type == "followup" else lengths[index]
        slots.append(Slot(
            slot=index,
            type=prompt_type,
            source_file=pick_file(prompt_type, files, randomizer),
            paste=pastes[index],
            context=contexts[index],
            roadmap_item=roadmap_item,
            target_chars=min(max(target_chars, 4), 1500),
            names_code=names_code[index],
        ))
    return slots


def describe_slot(slot: Slot) -> str:
    description = {
        "slot": slot.slot,
        "type": f"{slot.type}: {TYPE_DESCRIPTIONS[slot.type]}",
        "area": slot.source_file,
        "typed length": f"about {slot.target_chars} characters",
        "names_code": slot.names_code,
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
        recent = "\n".join(f"- {record.typed()[:120]}" for record in records[-40:]) or "(none yet)"
        prompt = BATCH_PROMPT.format(
            spec=spec_text,
            files=files_text,
            recent=recent,
            verbosity=settings.verbosity,
            slots="\n".join(describe_slot(slot) for slot in batch),
        )
        wanted = {slot.slot for slot in batch}
        by_slot = {}
        # Gemini sometimes answers a batch with one prompt, so short batches are asked again
        for attempt in range(BATCH_ATTEMPTS):
            try:
                generated, _ = client.ask_structured(
                    "generator", prompt, GeneratedPromptBatch, system=GENERATOR_SYSTEM,
                    tag=f"prompts:{spec.project_id}", sample_index=batch_start + attempt * 1_000_000,
                )
            except LLMError as error:
                # Finished batches are cached, so a rerun picks up where this stopped
                raise PartialLog(str(error), records) from error
            by_slot = {entry.slot: entry for entry in generated.prompts}
            if wanted <= by_slot.keys():
                break
        for slot in batch:
            if slot.slot not in by_slot:
                continue
            # About six prompts per workday, spread through the day
            timestamp = start_time + timedelta(days=slot.slot // 6, minutes=(slot.slot % 6) * 70)
            entry = by_slot[slot.slot]
            # The model sometimes pastes into slots that said not to, which pushed the paste rate up
            prompt, paste_spans = join_paste(entry.typed, entry.pasted if slot.paste else "")
            records.append(PromptRecord(
                id=f"{spec.project_id}_{slot.slot + 1:04d}",
                project_id=spec.project_id,
                timestamp=timestamp.isoformat(),
                type=slot.type,
                prompt=prompt,
                source_file=slot.source_file,
                mentions_context=slot.context,
                paste_spans=paste_spans,
            ))
    return records


def join_paste(typed: str, pasted: str) -> tuple[str, list[list[int]] | None]:
    typed, pasted = typed.strip(), pasted.strip("\n")
    if not pasted.strip():
        return typed, None
    prefix = f"{typed} " if typed else ""
    return prefix + pasted, [[len(prefix), len(prefix) + len(pasted)]]


def save_log(records: list[PromptRecord], path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w") as log_file:
        for record in records:
            log_file.write(record.model_dump_json() + "\n")


def load_log(path: Path) -> list[PromptRecord]:
    return [PromptRecord.model_validate_json(line) for line in path.read_text().splitlines() if line.strip()]

