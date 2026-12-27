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
        # An empty partial would wipe the last good log for nothing, and the cache already holds what finished
        if not error.records:
            typer.secho(f"{error}\nNo prompts finished, {log_path.name} left as it was", fg=typer.colors.RED, err=True)
            raise typer.Exit(1)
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
    project_directory = configuration.resolve(Path("data/projects") / project_id)
    # Realism was tuned against the generated sheet, so review drops don't move the domain-term ruler
    original_path = project_directory / "facts.generated.yaml"
    generated = measure(
        load_log(configuration.resolve(Path("data/logs") / f"{project_id}.jsonl")),
        load_fact_sheet(original_path if original_path.exists() else project_directory / "facts.yaml"),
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
    judge: bool = typer.Option(False, "--judge", help="Have the adversary model label the sheet too"),
    round_number: int = typer.Option(1, "--round", help="New rounds sample different real prompts"),
) -> None:
    from residue.prompt_generator import load_log
    from residue.realism import BLIND_JUDGE_SAMPLES, BLIND_JUDGE_VERSION, BLIND_PASS, judge_blind, make_blind_set, score_blind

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
        result = score_blind(guesses, answers)
        typer.echo(
            f"accuracy {result.accuracy:.0%} on {result.scored} scored ({result.remembered} remembered, left out), "
            f"generated caught {result.generated_caught:.0%}: {'pass' if result.passed else 'FAIL'}, pass is below 70%"
        )
        return
    if judge:
        answers = json.loads(key_path.read_text())
        client = LLMClient(configuration)
        # One sample swings by about 10 points at 60 prompts, so the judge's score is a mean
        runs = []
        for sample_index in range(BLIND_JUDGE_SAMPLES):
            labels = judge_blind(client, sheet_path.read_text(), len(answers), f"blind-judge:{project_id}", sample_index)
            runs.append({"labels": labels, "accuracy": score_blind(labels, answers).accuracy,
                         "generated_caught": score_blind(labels, answers).generated_caught})
        accuracy = sum(run["accuracy"] for run in runs) / len(runs)
        caught = sum(run["generated_caught"] for run in runs) / len(runs)
        judge_path = directory / f"blind_{project_id}_judge.json"
        judge_path.write_text(json.dumps({"judge": BLIND_JUDGE_VERSION, "runs": runs, "accuracy": accuracy}))
        typer.echo(
            f"judge accuracy {accuracy:.0%} (runs {', '.join(f'{run['accuracy']:.0%}' for run in runs)}), generated caught "
            f"{caught:.0%}: {'pass' if accuracy < BLIND_PASS else 'FAIL'}, pass is below 70%"
        )
        return

    generated = load_log(configuration.resolve(Path("data/logs") / f"{project_id}.jsonl"))
    real = [record for name in ["taide", "engrex"] for record in load_log(configuration.resolve(Path("data/real") / name / "prompts.jsonl"))]
    texts, answers = make_blind_set(generated, real, size, configuration.experiment.seed + round_number - 1)
    directory.mkdir(parents=True, exist_ok=True)
    sheet_path.write_text("\n\n".join(f"{index + 1:02d}. {text}" for index, text in enumerate(texts)) + "\n")
    guesses_path.write_text("".join(f"{index + 1:02d} \n" for index in range(len(texts))))
    key_path.write_text(json.dumps(answers))
    typer.echo(f"Read {sheet_path}\nWrite r (real) or g (generated) after each number in {guesses_path}, adding ! (r! or g!) if you remember writing it\nThen run: residue blind-test {project_id} --score")


# One keypress without Enter in a terminal, and a typed line when piped
def read_key() -> str:
    import sys

    if not sys.stdin.isatty():
        return sys.stdin.read(1).lower()
    import termios
    import tty

    descriptor = sys.stdin.fileno()
    previous = termios.tcgetattr(descriptor)
    try:
        tty.setraw(descriptor)
        key = sys.stdin.read(1)
        # Arrow keys arrive as escape, [, letter, so they're read whole instead of as three keys
        if key == "\x1b":
            sequence = sys.stdin.read(2)
            key = {"[A": "up", "[B": "down"}.get(sequence, "")
    finally:
        termios.tcsetattr(descriptor, termios.TCSADRAIN, previous)
    if key == "\x03":
        raise KeyboardInterrupt
    return key if len(key) > 1 else key.lower()


@app.command()
def review(
    project_id: Optional[str] = typer.Argument(None, help="Leave out to see every project's status and start the next unreviewed one"),
    redo: bool = typer.Option(False, "--redo", help="Forget earlier decisions for this project and start over"),
) -> None:
    import shutil

    from residue.attack import load_fact_sheet
    from residue.projects import load_code_files
    from residue.prompt_generator import load_log
    from residue.review import (
        apply_review, gather_evidence, load_decisions, review_markdown, save_decisions, write_fact_sheet,
    )

    configuration = load_configuration()
    projects_directory = configuration.resolve(Path("data/projects"))
    if project_id is None:
        projects = sorted(path.name for path in projects_directory.iterdir() if (path / "facts.yaml").exists())
        for name in projects:
            done = (projects_directory / name / "REVIEW.md").exists()
            started = (projects_directory / name / "review.json").exists()
            status = typer.style("reviewed", fg=typer.colors.GREEN) if done else ("in progress" if started else "not started")
            typer.echo(f"{name}  {status}")
        remaining = [name for name in projects if not (projects_directory / name / "REVIEW.md").exists()]
        if not remaining:
            typer.echo("Every fact sheet is reviewed")
            return
        project_id = remaining[0]
        if not typer.confirm(f"\nReview {project_id} now?", default=True):
            return

    directory = projects_directory / project_id
    sheet_path, decisions_path = directory / "facts.yaml", directory / "review.json"
    original_path = directory / "facts.generated.yaml"
    # Reviews always start from the generated sheet, so a redo sees the facts that were dropped
    sheet = load_fact_sheet(original_path if original_path.exists() else sheet_path)
    code_files = load_code_files(directory)
    log_path = configuration.resolve(Path("data/logs") / f"{project_id}.jsonl")
    records = load_log(log_path) if log_path.exists() else []
    evidence = gather_evidence(sheet, code_files, records)
    decisions = {} if redo else load_decisions(decisions_path)

    typer.echo(f"\n{project_id}: {len(evidence)} facts, {len(records)} prompts in the log. Drop facts that are trivial or that "
               "nothing in the code could reveal. Weights and missing file references are fixed automatically.")
    index = next((position for position, item in enumerate(evidence) if item.fact.id not in decisions), len(evidence))
    while index < len(evidence):
        item = evidence[index]
        fact = item.fact
        decision = decisions.get(fact.id, {})
        typer.echo("\n" + typer.style(f"[{index + 1}/{len(evidence)}] {fact.id}  {fact.category}  weight {fact.weight}", bold=True))
        typer.echo(f"  {decision.get('text') or fact.text}")
        references = [typer.style(f"ok {path}", fg=typer.colors.GREEN) for path in item.refs_found]
        references += [typer.style(f"missing {path}", fg=typer.colors.RED) for path in item.refs_missing]
        typer.echo(f"  files: {', '.join(references) or 'none listed'}")
        absent = sorted(set(item.terms) - set(item.terms_in_code))
        typer.echo(f"  terms in code {len(item.terms_in_code)}/{len(item.terms)}: {', '.join(item.terms_in_code) or '-'}"
                   + (f"  (not in code: {', '.join(absent)})" if absent else ""))
        typer.echo(f"  prompts touching it: {item.prompt_hits}" + (f'  e.g. "{item.example}"' if item.example else ""))
        for warning in item.flags:
            typer.secho(f"  ! {warning}", fg=typer.colors.YELLOW)
        if decision:
            typer.echo(f"  earlier decision: {decision['action']}" + (f", note: {decision['note']}" if decision.get("note") else ""))
        typer.echo("  [k]eep  [d]rop  [e]dit text  [n]ote  [b]ack/up  down  [q]uit (progress is saved) ", nl=False)
        key = read_key()
        typer.echo(key)
        if key == "q":
            save_decisions(decisions_path, decisions)
            typer.echo(f"Saved. Run residue review {project_id} to pick up here")
            return
        if key in {"b", "up"}:
            index = max(index - 1, 0)
            continue
        # Down only moves past facts already decided, so it can't skip one
        if key == "down":
            if fact.id in decisions:
                index += 1
            continue
        if key in {"k", "d"}:
            decisions[fact.id] = {**decision, "action": "keep" if key == "k" else "drop"}
        elif key == "e":
            new_text = typer.prompt("  new text", default=decision.get("text") or fact.text)
            decisions[fact.id] = {**decision, "action": "keep", "text": new_text if new_text != fact.text else None}
        elif key == "n":
            decisions[fact.id] = {**decision, "action": decision.get("action", "keep"), "note": typer.prompt("  note")}
        else:
            continue
        save_decisions(decisions_path, decisions)
        if key != "n":
            index += 1

    kept = sum(1 for item in evidence if decisions[item.fact.id]["action"] == "keep")
    dropped = [item.fact.id for item in evidence if decisions[item.fact.id]["action"] == "drop"]
    typer.echo(f"\n{kept} of {len(evidence)} facts kept" + (f", dropping {', '.join(dropped)}" if dropped else ""))
    if kept < len(evidence) / 2:
        typer.secho("  That drops more than half the sheet. Press b at any fact next time to go back, or use --redo", fg=typer.colors.YELLOW)
    if not typer.confirm("Write facts.yaml and REVIEW.md?", default=kept >= len(evidence) / 2):
        typer.echo(f"Nothing written. Decisions are saved, rerun residue review {project_id}")
        return
    if not original_path.exists():
        shutil.copy(sheet_path, original_path)
    write_fact_sheet(apply_review(sheet, decisions, code_files), sheet_path)
    (directory / "REVIEW.md").write_text(review_markdown(project_id, evidence, decisions))
    typer.secho(f"Wrote {sheet_path} and REVIEW.md", fg=typer.colors.GREEN)
    typer.echo(f"Domain-term realism depends on the fact sheet, so rerun: residue realism {project_id}")


if __name__ == "__main__":
    app()


DEV_RESULTS = ["data/results/adv-dev-v0/proj_01_adversary.json", "data/results/adv-dev-v0/proj_02_adversary.json"]


def grading_pairs(configuration, count: int = 100):
    from residue.attack import load_fact_sheet
    from residue.grading import pair_pool, sample_pairs

    results, sheets = {}, {}
    for relative in DEV_RESULTS:
        rows = json.loads(configuration.resolve(Path(relative)).read_text())
        project_id = rows[0]["project_id"]
        results[project_id] = rows
        sheets[project_id] = load_fact_sheet(configuration.resolve(Path("data/projects") / project_id / "facts.yaml"))
    pool = {pair.pair_id: pair for pair in pair_pool(results, sheets)}
    # The chosen pairs are written once, so a later change to the pool can't swap them
    chosen_path = configuration.resolve(Path("data/grades/pairs.json"))
    if not chosen_path.exists():
        chosen_path.parent.mkdir(parents=True, exist_ok=True)
        chosen_path.write_text(json.dumps([pair.pair_id for pair in sample_pairs(list(pool.values()), count, seed=1211)], indent=2))
    return [pool[pair_id] for pair_id in json.loads(chosen_path.read_text())], sheets


@app.command()
def grade() -> None:
    from residue.attack import JUDGE_RUBRIC
    from residue.grading import format_reconstruction, load_grades, save_grades

    configuration = load_configuration()
    pairs, _ = grading_pairs(configuration)
    grades_path = configuration.resolve(Path("data/grades/human.json"))
    grades = load_grades(grades_path)
    typer.echo(f"\nGrade whether each reconstruction reveals the fact, by this rubric (the judge uses the same text):\n\n{JUDGE_RUBRIC}\n")
    typer.echo(f"{len(grades)} of {len(pairs)} graded. The judge's grades stay hidden until `residue kappa`.")
    index = next((position for position, pair in enumerate(pairs) if pair.pair_id not in grades), len(pairs))
    shown_group = None
    keys = {"0": "0", "h": "0.5", "1": "1"}
    while index < len(pairs):
        pair = pairs[index]
        group = (pair.project_id, pair.n)
        if group != shown_group:
            typer.echo("\n" + typer.style(f"=== {pair.project_id}, reconstruction from the first {pair.n} prompts ===", bold=True))
            typer.echo(format_reconstruction(pair.reconstruction))
            shown_group = group
        earlier = grades.get(pair.pair_id)
        typer.echo("\n" + typer.style(f"[{index + 1}/{len(pairs)}] {pair.fact.id}  {pair.fact.category}", bold=True))
        typer.echo(f"  {pair.fact.text}")
        if earlier:
            typer.echo(f"  earlier grade: {earlier['score']}" + (f", note: {earlier['note']}" if earlier.get("note") else ""))
        typer.echo("  [1] revealed  [h]alf  [0] not  [n]ote  [r]eprint reconstruction  [?] rubric  [b]ack/up  down  [q]uit ", nl=False)
        key = read_key()
        typer.echo(key)
        if key == "q":
            save_grades(grades_path, grades)
            typer.echo("Saved. Run residue grade to pick up here")
            return
        if key in {"b", "up"}:
            index = max(index - 1, 0)
            continue
        if key == "down":
            if pair.pair_id in grades:
                index += 1
            continue
        if key == "r":
            shown_group = None
            continue
        if key == "?":
            typer.echo(f"\n{JUDGE_RUBRIC}")
            continue
        if key == "n":
            grades[pair.pair_id] = {**(earlier or {"score": None}), "note": typer.prompt("  note")}
            save_grades(grades_path, grades)
            continue
        if key not in keys:
            continue
        grades[pair.pair_id] = {**(earlier or {}), "score": keys[key]}
        save_grades(grades_path, grades)
        index += 1
    missing = [pair.pair_id for pair in pairs if not (grades.get(pair.pair_id) or {}).get("score")]
    if missing:
        typer.secho(f"{len(missing)} pairs have a note but no grade, starting with {missing[0]}", fg=typer.colors.YELLOW)
        return
    typer.secho(f"All {len(pairs)} pairs graded. Next: residue kappa", fg=typer.colors.GREEN)


@app.command()
def grade_model(role: str = typer.Option("reference_grader")) -> None:
    from residue.attack import judge
    from residue.grading import save_grades
    from residue.schemas import FactSheet

    configuration = load_configuration()
    output_path = configuration.resolve(Path("data/grades") / f"{role}.json")
    # The in-session Opus grades live here too, so they're never overwritten
    if output_path.exists():
        typer.secho(f"{output_path} already exists, move it first", fg=typer.colors.RED)
        raise typer.Exit(1)
    pairs, _ = grading_pairs(configuration)
    client = LLMClient(configuration)
    grades = {}
    groups: dict[tuple[str, int], list] = {}
    for pair in pairs:
        groups.setdefault((pair.project_id, pair.n), []).append(pair)
    # Only the sampled facts are shown, so the grader can't lean on the rest of the sheet
    for (project_id, n_value), group in groups.items():
        sheet = FactSheet(project_id=project_id, facts=[pair.fact for pair in group])
        verdicts = judge(client, sheet, group[0].reconstruction, tag=f"grade:{role}:{project_id}:n{n_value}", role=role)
        for pair in group:
            score = {0.0: "0", 0.5: "0.5", 1.0: "1"}[verdicts[pair.fact.id]["score"]]
            grades[pair.pair_id] = {"score": score, "reason": verdicts[pair.fact.id]["reason"]}
    model_name = configuration.role(role).model.split(":")[-1]
    save_grades(output_path, grades)
    typer.echo(f"{len(grades)} pairs graded by {model_name}, saved to data/grades/{role}.json. Next: residue kappa --reference {role}")


@app.command()
def kappa(
    partial: bool = typer.Option(False, "--partial", help="Score only the pairs graded so far"),
    reference: str = typer.Option("human", help="human, or a model grader's role such as reference_grader"),
) -> None:
    from residue.attack import JUDGE_VERSION, judge
    from residue.grading import cohen_kappa, confusion, load_grades

    configuration = load_configuration()
    pairs, sheets = grading_pairs(configuration)
    grades = load_grades(configuration.resolve(Path("data/grades") / f"{reference}.json"))
    graded = [pair for pair in pairs if (grades.get(pair.pair_id) or {}).get("score")]
    # Seeing the judge's grades first would bias the rest of the hand grading
    if len(graded) < len(pairs) and not partial:
        typer.secho(f"Only {len(graded)} of {len(pairs)} pairs are graded. Finish with residue grade, or pass --partial", fg=typer.colors.RED)
        raise typer.Exit(1)
    client = LLMClient(configuration)
    judged: dict[tuple[str, int], dict] = {}
    human, machine, rows = [], [], []
    for pair in graded:
        group = (pair.project_id, pair.n)
        # The judge grades the whole sheet at once, as it does in a real run
        if group not in judged:
            judged[group] = judge(client, sheets[pair.project_id], pair.reconstruction, tag=f"kappa:{pair.project_id}:n{pair.n}")
        verdict = judged[group][pair.fact.id]
        judge_score = {0.0: "0", 0.5: "0.5", 1.0: "1"}[verdict["score"]]
        human.append(grades[pair.pair_id]["score"])
        machine.append(judge_score)
        rows.append({"pair_id": pair.pair_id, "category": pair.fact.category, "human": human[-1], "judge": judge_score,
                     "reason": verdict["reason"], "note": grades[pair.pair_id].get("note"),
                     "reference_reason": grades[pair.pair_id].get("reason")})
    value = cohen_kappa(human, machine)
    agreement = sum(a == b for a, b in zip(human, machine)) / len(human)
    table = confusion(human, machine)
    output_path = configuration.resolve(Path("data/grades") / f"kappa_{JUDGE_VERSION}_vs_{reference}.json")
    output_path.write_text(json.dumps({"judge": JUDGE_VERSION, "reference": reference, "pairs": len(rows), "kappa": value, "agreement": agreement,
                                       "confusion_human_by_judge": table, "rows": rows}, indent=2))
    typer.echo(f"{JUDGE_VERSION}: kappa {value:.3f}, agreement {agreement:.0%} over {len(rows)} pairs ({'pass' if value >= 0.6 else 'FAIL'} at 0.6)")
    typer.echo(f"{reference} \\ judge   0   0.5   1")
    for row_label, columns in table.items():
        typer.echo(f"  {row_label:>5}      " + "  ".join(f"{columns[label]:>3}" for label in ("0", "0.5", "1")))
    typer.echo(f"Disagreements with reasons are in {output_path}")
