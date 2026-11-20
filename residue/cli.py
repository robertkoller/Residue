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
    from residue.prompt_generator import generate_log, save_log
    from residue.schemas import ProjectSpec

    configuration = load_configuration()
    client = LLMClient(configuration)
    project_directory = configuration.resolve(Path("data/projects") / project_id)
    spec = ProjectSpec.model_validate_json((project_directory / "spec.json").read_text())
    try:
        records = generate_log(
            client, spec, load_code_files(project_directory), count, configuration.generator, configuration.experiment.seed
        )
    except LLMError as error:
        typer.secho(str(error), fg=typer.colors.RED, err=True)
        raise typer.Exit(1)
    save_log(records, configuration.resolve(Path("data/logs") / f"{project_id}.jsonl"))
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


if __name__ == "__main__":
    app()
