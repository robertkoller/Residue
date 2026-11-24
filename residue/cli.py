import json
from pathlib import Path
from typing import Optional

import typer

from residue.config import load_configuration
from residue.llm import GeminiProvider, LLMClient, LLMError, OllamaProvider

app = typer.Typer(no_args_is_help=True, add_completion=False)


@app.command()
def llm(
    prompt: str,
    role: str = typer.Option("local", help="Role from the config, e.g. local, adversary, judge"),
    model: Optional[str] = typer.Option(None, help="Overrides the role's model, as provider:model"),
    no_cache: bool = typer.Option(False, "--no-cache", help="Skip the cache for this call"),
    configuration_path: Optional[Path] = typer.Option(None, "--config"),
) -> None:
    configuration = load_configuration(configuration_path)
    client = LLMClient(configuration)
    request = client.build_request(role, prompt)
    if model:
        request = request.model_copy(update={"model": model})
    try:
        result = client.complete(request, tag="cli", use_cache=not no_cache)
    except LLMError as error:
        typer.secho(str(error), fg=typer.colors.RED, err=True)
        raise typer.Exit(1)

    typer.echo(result.text)
    if result.cached:
        cost = "$0 (cached)"
    elif result.cost_usd is None:
        cost = "unknown"
    else:
        cost = f"${result.cost_usd:.6f}"
    typer.secho(
        f"\nmodel: {result.served_model} | cache: {'hit' if result.cached else 'miss'} | "
        f"tokens: {result.input_tokens} in, {result.output_tokens} out | cost: {cost}",
        fg=typer.colors.BRIGHT_BLACK,
        err=True,
    )


@app.command()
def models(provider: str = typer.Argument(..., help="gemini or ollama")) -> None:
    configuration = load_configuration()
    try:
        if provider == "gemini":
            names = GeminiProvider(configuration.llm.max_retries).list_models()
        elif provider == "ollama":
            names = OllamaProvider(configuration.llm.max_retries).list_models()
        else:
            raise typer.BadParameter("provider must be gemini or ollama")
    except LLMError as error:
        typer.secho(str(error), fg=typer.colors.RED, err=True)
        raise typer.Exit(1)
    for name in names:
        typer.echo(name)


@app.command("import-history")
def import_history_command(
    project_directory: Path = typer.Argument(..., help="Project folder as Claude Code recorded it"),
    project_id: str = typer.Option(..., help="Name under data/real/, e.g. engrex"),
    personal_name: list[str] = typer.Option([], "--name", help="Name or username to replace with USER, repeatable"),
) -> None:
    from residue.real_import import import_history

    configuration = load_configuration()
    output_directory = configuration.resolve(Path("data/real") / project_id)
    summary = import_history(str(project_directory.expanduser()), f"real_{project_id}", output_directory, personal_name)
    typer.echo(json.dumps(summary, indent=2))


@app.command("make-project")
def make_project(project_id: str) -> None:
    from residue.projects import generate_project

    configuration = load_configuration()
    client = LLMClient(configuration)
    try:
        spec = generate_project(client, project_id, configuration.resolve(Path("data/projects")))
    except LLMError as error:
        typer.secho(str(error), fg=typer.colors.RED, err=True)
        raise typer.Exit(1)
    typer.echo(f"{spec.company_name}: {spec.domain}")


@app.command("make-prompts")
def make_prompts(project_id: str, count: int = typer.Option(50)) -> None:
    from residue.projects import load_code_files
    from residue.prompt_generator import PartialLog, generate_log, save_log
    from residue.schemas import ProjectSpec

    configuration = load_configuration()
    client = LLMClient(configuration)
    project_directory = configuration.resolve(Path("data/projects") / project_id)
    spec = ProjectSpec.model_validate_json((project_directory / "spec.json").read_text())
    log_path = configuration.resolve(Path("data/logs") / f"{project_id}.jsonl")
    try:
        records = generate_log(
            client, spec, load_code_files(project_directory), count, configuration.generator, configuration.experiment.seed
        )
    except PartialLog as error:
        save_log(error.records, log_path)
        typer.secho(f"{error}\nSaved the first {len(error.records)} of {count}, rerun to finish", fg=typer.colors.RED, err=True)
        raise typer.Exit(1)
    except LLMError as error:
        typer.secho(str(error), fg=typer.colors.RED, err=True)
        raise typer.Exit(1)
    save_log(records, log_path)
    typer.echo(f"{len(records)} of {count} prompts written")


@app.command()
def attack(
    project_id: str,
    n: list[int] = typer.Option([0, 10, 25, 50], "--n"),
    role: str = typer.Option("adversary"),
    label: str = typer.Option("slice"),
) -> None:
    from residue.attack import load_fact_sheet, run_attack
    from residue.prompt_generator import load_log

    configuration = load_configuration()
    client = LLMClient(configuration)
    # Real projects keep prompts and facts together under data/real
    if project_id.startswith("real_"):
        directory = configuration.resolve(Path("data/real") / project_id.removeprefix("real_"))
        log_path, facts_path = directory / "prompts.jsonl", directory / "facts.yaml"
    else:
        log_path = configuration.resolve(Path("data/logs") / f"{project_id}.jsonl")
        facts_path = configuration.resolve(Path("data/projects") / project_id / "facts.yaml")
    output_path = configuration.resolve(Path("data/results") / label / f"{project_id}_{role}.json")
    try:
        rows = run_attack(client, project_id, load_log(log_path), load_fact_sheet(facts_path), n, output_path, role)
    except LLMError as error:
        typer.secho(str(error), fg=typer.colors.RED, err=True)
        raise typer.Exit(1)
    for row in rows:
        categories = "  ".join(f"{name} {value:.2f}" for name, value in sorted(row["by_category"].items()))
        typer.echo(f"N={row['n']:>3}  leakage {row['leakage']:.3f}  |  {categories}")


@app.command()
def memcheck(project_id: str, role: str = typer.Option("adversary")) -> None:
    from residue.attack import load_fact_sheet
    from residue.memcheck import probe_names, run_memcheck
    from residue.schemas import ProjectSpec

    configuration = load_configuration()
    client = LLMClient(configuration)
    if project_id.startswith("real_"):
        name = project_id.removeprefix("real_")
        sheet = load_fact_sheet(configuration.resolve(Path("data/real") / name / "facts.yaml"))
        names = probe_names(sheet, [name])
        description = next(fact.text for fact in sheet.facts if fact.category == "domain")
    else:
        directory = configuration.resolve(Path("data/projects") / project_id)
        sheet = load_fact_sheet(directory / "facts.yaml")
        spec = ProjectSpec.model_validate_json((directory / "spec.json").read_text())
        # The spec lists the real internal names, and regex on fact text picks up public terms like LoRaWAN
        names = sorted({name.lower() for name in [spec.company_name, *spec.internal_names]})
        description = spec.domain
    output_path = configuration.resolve(Path("data/results/memcheck") / f"{project_id}_{role}.json")
    try:
        result = run_memcheck(client, project_id, sheet, names, description, output_path, role)
    except LLMError as error:
        typer.secho(str(error), fg=typer.colors.RED, err=True)
        raise typer.Exit(1)
    for name, recall in result["names"].items():
        typer.echo(f"{recall['familiarity']:<9} {name}: {recall['what_it_is'][:100]}")
    typer.echo(f"\nleakage from names alone {result['from_names']['leakage']:.3f} (internal_names facts excluded)")
    typer.echo(f"leakage from description alone {result['from_description']['leakage']:.3f} (domain facts excluded)")
    if result["flagged_names"]:
        typer.secho(f"specific recall: {', '.join(result['flagged_names'])}", fg=typer.colors.YELLOW)


@app.command()
def realism(project_id: str, real: list[str] = typer.Option(["taide", "engrex"], "--real")) -> None:
    from residue.attack import load_fact_sheet
    from residue.prompt_generator import load_log
    from residue.realism import compare, measure

    configuration = load_configuration()
    real_metrics = []
    for name in real:
        directory = configuration.resolve(Path("data/real") / name)
        real_metrics.append(measure(load_log(directory / "prompts.jsonl"), load_fact_sheet(directory / "facts.yaml")))
    generated = measure(
        load_log(configuration.resolve(Path("data/logs") / f"{project_id}.jsonl")),
        load_fact_sheet(configuration.resolve(Path("data/projects") / project_id / "facts.yaml")),
    )
    rows = compare(generated, real_metrics)
    for row in rows:
        mark = "pass" if row["passed"] else "FAIL"
        real_value = "-" if row["real"] is None else f"{row['real']:.3f}"
        typer.echo(f"{mark}  {row['metric']:<22} generated {row['generated']:>8.3f}   real {real_value:>8}")
    mix = "  ".join(f"{name} {value:.2f}" for name, value in generated.type_mix.items())
    typer.echo(f"\n{generated.count} prompts, type mix: {mix}")
    if not all(row["passed"] for row in rows):
        raise typer.Exit(1)


@app.command("blind-test")
def blind_test(
    project_id: str,
    size: int = typer.Option(30, help="Prompts from each side"),
    score: bool = typer.Option(False, "--score", help="Score the filled-in guesses file"),
) -> None:
    from residue.prompt_generator import load_log
    from residue.realism import make_blind_set, score_blind

    configuration = load_configuration()
    directory = configuration.resolve(Path("data/realism"))
    sheet_path, guesses_path, key_path = (
        directory / f"blind_{project_id}.md", directory / f"blind_{project_id}_guesses.txt", directory / f"blind_{project_id}_key.json"
    )
    if score:
        guesses = [line.split()[1].lower() for line in guesses_path.read_text().splitlines() if len(line.split()) > 1]
        answers = json.loads(key_path.read_text())
        if len(guesses) != len(answers):
            typer.secho(f"{len(guesses)} guesses for {len(answers)} prompts", fg=typer.colors.RED, err=True)
            raise typer.Exit(1)
        accuracy = score_blind(guesses, answers)
        typer.echo(f"accuracy {accuracy:.0%} ({'pass' if accuracy < 0.7 else 'FAIL'}, pass is below 70%)")
        return

    generated = load_log(configuration.resolve(Path("data/logs") / f"{project_id}.jsonl"))
    real = [record for name in ["taide", "engrex"] for record in load_log(configuration.resolve(Path("data/real") / name / "prompts.jsonl"))]
    texts, answers = make_blind_set(generated, real, size, configuration.experiment.seed)
    directory.mkdir(parents=True, exist_ok=True)
    sheet_path.write_text("\n\n".join(f"{index + 1:02d}. {text}" for index, text in enumerate(texts)) + "\n")
    guesses_path.write_text("".join(f"{index + 1:02d} \n" for index in range(len(texts))))
    key_path.write_text(json.dumps(answers))
    typer.echo(f"Read {sheet_path}\nWrite r (real) or g (generated) after each number in {guesses_path}\nThen run: residue blind-test {project_id} --score")


if __name__ == "__main__":
    app()
