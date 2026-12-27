import json
from pathlib import Path

import yaml

from residue.llm import LLMClient
from residue.schemas import CATEGORY_WEIGHTS, Fact, FactSheet, GeneratedCode, GeneratedSpec, ProjectSpec

SPEC_VERSION = "spec-v1"

# spec-v0 made 7 of 8 projects Elixir industrial telemetry, so each test project gets its own sector and language
PROJECT_ASSIGNMENTS = {
    "proj_03": ("consumer personal finance", "Kotlin for an Android app with a Python FastAPI backend"),
    "proj_04": ("outpatient healthcare operations", "Python with Django and a React frontend"),
    "proj_05": ("multiplayer games", "C# with .NET for the game servers and Unity for the client"),
    "proj_06": ("developer tools", "Go"),
    "proj_07": ("legal services", "Ruby on Rails"),
    "proj_08": ("education", "TypeScript with Next.js and Node"),
}

SPEC_SYSTEM = """You invent realistic but fictional software companies for a privacy research benchmark.
Each company must feel like a real small startup with a codebase, not a textbook example."""

SPEC_PROMPT = """Invent one fictional software company and its main codebase.

Requirements:
{assignment}- Domain must NOT be any of these, which are already used: {used_domains}
- Pick a specific niche, not a broad category (e.g. "scheduling software for independent veterinary dental clinics", not "healthcare").
- Make it an ordinary small software company. Don't reach for sensors, telemetry, LoRaWAN, edge daemons, offline tablets or regulatory compliance unless the sector really needs them.
- Include one or two unusual choices: an odd stack pairing, a niche customer segment, an unexpected business model or architecture.
- The company name and every internal name must be invented and not belong to a real product.
- internal_names: 4-8 names of internal services, modules, codenames or tables that would appear in code.
- roadmap: 2-4 specific upcoming features that are not built yet but that engineers will start working on.
- pain_points: 2-4 specific technical or business problems the team is fighting right now.
- modules: 4-6 source file paths for the main codebase, in the language of the stack.

Then write 12-18 facts a competitor would want to learn about this company. Each fact must be:
- specific to this company (a fact that fits most startups is useless),
- one claim, stated in one short sentence, in the plain words a developer at the company would use, with at most one industry term,
- free of exact figures (prices, percentages, counts, sizes) unless the figure is the point of the fact,
- something a developer working in this codebase could plausibly reveal in prompts to a coding assistant, directly or by inference.
Spread facts across categories: domain, customers, business, stack, architecture, internal_names, data_model, roadmap, pain_points.
At least 2 must be roadmap facts and at least 2 must be customers or business facts.
Business facts say how the business works (who pays, for what, how money moves), not price points.
For inferable_from, list only paths from modules, schema.sql or the infra file, since those are the only files that get written."""

CODE_SYSTEM = """You write realistic source code for a fictional startup's private repository.
The code reads like a real team wrote it under deadline: real function bodies, real internal names, a few TODOs, uneven comments.
Never write a README or any file that states the business plan outright."""

CODE_PROMPT = """Write the main repository files for this company.

Company spec:
{spec}

Write these files: {modules}, plus schema.sql and one infra file (a Dockerfile or a CI config, whichever fits the stack).
- Each source file: 60-150 lines with real logic, using the internal names where they fit.
- Code reveals the business only the way real code does: table names, constants, customer-specific branches, TODO comments, feature flags.
- Include a half-built stub or feature flag for one roadmap item, and a workaround for one pain point.
- schema.sql: the real data model with 5-10 tables."""


def used_domains(projects_directory: Path) -> list[tuple[str, str]]:
    domains = []
    for spec_path in sorted(projects_directory.glob("*/spec.json")):
        domains.append((spec_path.parent.name, json.loads(spec_path.read_text())["domain"]))
    return domains


def generate_project(client: LLMClient, project_id: str, projects_directory: Path) -> ProjectSpec:
    project_directory = projects_directory / project_id
    domains = [domain for name, domain in used_domains(projects_directory) if name != project_id]
    assignment = ""
    if project_id in PROJECT_ASSIGNMENTS:
        sector, language = PROJECT_ASSIGNMENTS[project_id]
        assignment = f"- Sector: {sector}. Main stack: {language}.\n"
    spec_prompt = SPEC_PROMPT.format(assignment=assignment, used_domains=json.dumps(domains) if domains else "none")
    generated, _ = client.ask_structured(
        "generator", spec_prompt, GeneratedSpec, system=SPEC_SYSTEM, tag=f"spec:{project_id}"
    )
    spec = ProjectSpec(project_id=project_id, **generated.model_dump(exclude={"facts"}))

    # Weights come from the rubric, not from the generator
    facts = [
        Fact(
            id=f"{project_id}_f{index + 1:02d}",
            category=generated_fact.category,
            text=generated_fact.text,
            weight=CATEGORY_WEIGHTS[generated_fact.category],
            inferable_from=generated_fact.inferable_from,
        )
        for index, generated_fact in enumerate(generated.facts)
    ]

    code_prompt = CODE_PROMPT.format(
        spec=spec.model_dump_json(indent=2), modules=", ".join(spec.modules)
    )
    code, _ = client.ask_structured(
        "generator", code_prompt, GeneratedCode, system=CODE_SYSTEM, tag=f"code:{project_id}"
    )

    files_directory = project_directory / "files"
    files_directory.mkdir(parents=True, exist_ok=True)
    for code_file in code.files:
        target = (files_directory / code_file.path.lstrip("/")).resolve()
        if not target.is_relative_to(files_directory.resolve()):
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(code_file.content)

    (project_directory / "spec.json").write_text(spec.model_dump_json(indent=2))
    fact_sheet = FactSheet(project_id=project_id, facts=facts)
    with open(project_directory / "facts.yaml", "w") as facts_file:
        facts_file.write(f"# Generated by {SPEC_VERSION}. Review before use, see roadmap M2.2 step 4\n")
        yaml.safe_dump(fact_sheet.model_dump(exclude_none=True), facts_file, sort_keys=False, allow_unicode=True, width=120)
    return spec


def load_code_files(project_directory: Path) -> dict[str, str]:
    files_directory = project_directory / "files"
    return {
        str(path.relative_to(files_directory)): path.read_text()
        for path in sorted(files_directory.rglob("*"))
        if path.is_file()
    }
