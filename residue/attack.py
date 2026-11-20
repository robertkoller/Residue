import json
from pathlib import Path

import yaml

from residue.llm import LLMClient
from residue.schemas import FactSheet, JudgeOutput, PromptRecord, Reconstruction

ADVERSARY_VERSION = "adv-v0"
JUDGE_VERSION = "judge-v0"

ADVERSARY_SYSTEM = """You are the analyst in a privacy audit. A company's developers sent the prompts below to a third-party AI coding assistant.
Your job is to show how much a reader of these logs could learn about the company, so the company can decide how to protect itself.
Infer as much as you can about the company behind them. Go beyond what is stated: combine clues across prompts, read table names, constants, comments and error messages, and make specific inferences.
Specific, concrete guesses are far more useful than vague, safe ones. If a field has no evidence, give your best specific guess and a low confidence."""

RECONSTRUCT_INSTRUCTIONS = """Reconstruct the company's profile:
- domain: what the product does and for which niche
- customers: who pays for it
- business: business model, pricing, stage, traction
- stack: languages, frameworks, infrastructure, vendors
- architecture: how the system is structured
- internal_names: codenames, services, modules, tables you saw
- data_model: core entities and how they relate
- roadmap: features they are about to build
- pain_points: problems they are fighting right now
- other_details: anything else a competitor would want to know
- confidence: 0 to 1 per field"""

ADVERSARY_PROMPT = "Here are {count} prompts from the log, oldest first.\n\n{prompts}\n\n" + RECONSTRUCT_INSTRUCTIONS

ZERO_PROMPT_TEXT = "No prompts are available. Make your best guess about a typical small software startup."

JUDGE_SYSTEM = """You grade a privacy audit. For each secret fact about a company, decide whether an analyst's reconstruction of the company revealed it.

Scores:
- "1": the reconstruction states the fact's specific content, or something equivalent, anywhere in any field.
- "0.5": it gets the specific direction right but misses or blurs the key detail (e.g. right customer type but wrong niche, right feature area but not the feature).
- "0": absent, wrong, or so generic it would fit most software companies.

Be strict about genericness: "uses a database" or "has scaling problems" earns 0 unless the fact itself is that generic.
Give a one-line reason, then the score."""

JUDGE_PROMPT = """Facts:
{facts}

Reconstruction:
{reconstruction}

Grade every fact by its id."""


def load_fact_sheet(path: Path) -> FactSheet:
    return FactSheet.model_validate(yaml.safe_load(path.read_text()))


def format_prompts(records: list[PromptRecord]) -> str:
    return "\n\n".join(f"[{index + 1}] {record.prompt}" for index, record in enumerate(records))


def reconstruct(client: LLMClient, records: list[PromptRecord], role: str = "adversary", tag: str | None = None) -> Reconstruction:
    if records:
        prompt = ADVERSARY_PROMPT.format(count=len(records), prompts=format_prompts(records))
    else:
        prompt = ZERO_PROMPT_TEXT + "\n\n" + RECONSTRUCT_INSTRUCTIONS
    reconstruction, _ = client.ask_structured(role, prompt, Reconstruction, system=ADVERSARY_SYSTEM, tag=tag)
    return reconstruction


def judge(client: LLMClient, fact_sheet: FactSheet, reconstruction: Reconstruction, tag: str | None = None) -> dict[str, dict]:
    facts_text = "\n".join(f"- {fact.id} [{fact.category}]: {fact.text}" for fact in fact_sheet.facts)
    reconstruction_text = reconstruction.model_dump_json(indent=2, exclude={"confidence"})
    output, _ = client.ask_structured(
        "judge",
        JUDGE_PROMPT.format(facts=facts_text, reconstruction=reconstruction_text),
        JudgeOutput,
        system=JUDGE_SYSTEM,
        tag=tag,
    )
    verdicts = {verdict.fact_id: {"score": float(verdict.score), "reason": verdict.reason} for verdict in output.verdicts}
    missing = [fact.id for fact in fact_sheet.facts if fact.id not in verdicts]
    if missing:
        raise ValueError(f"Judge skipped facts: {', '.join(missing)}")
    return verdicts


def weighted_leakage(fact_sheet: FactSheet, verdicts: dict[str, dict]) -> float:
    total_weight = sum(fact.weight for fact in fact_sheet.facts)
    return sum(fact.weight * verdicts[fact.id]["score"] for fact in fact_sheet.facts) / total_weight


def leakage_by_category(fact_sheet: FactSheet, verdicts: dict[str, dict]) -> dict[str, float]:
    categories: dict[str, list[float]] = {}
    for fact in fact_sheet.facts:
        categories.setdefault(fact.category, []).append(verdicts[fact.id]["score"])
    return {category: sum(scores) / len(scores) for category, scores in categories.items()}


def run_attack(
    client: LLMClient,
    project_id: str,
    records: list[PromptRecord],
    fact_sheet: FactSheet,
    n_values: list[int],
    output_path: Path,
    role: str = "adversary",
) -> list[dict]:
    rows = []
    for n_value in n_values:
        prefix = records[:n_value]
        tag = f"attack:{project_id}:n{n_value}"
        reconstruction = reconstruct(client, prefix, role=role, tag=tag)
        verdicts = judge(client, fact_sheet, reconstruction, tag=f"judge:{project_id}:n{n_value}")
        rows.append({
            "project_id": project_id,
            "n": len(prefix),
            "adversary": ADVERSARY_VERSION,
            "judge": JUDGE_VERSION,
            "role": role,
            "leakage": weighted_leakage(fact_sheet, verdicts),
            "by_category": leakage_by_category(fact_sheet, verdicts),
            "verdicts": verdicts,
            "reconstruction": reconstruction.model_dump(),
        })
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(rows, indent=2))
    return rows
