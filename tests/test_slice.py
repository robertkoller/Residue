from residue.attack import leakage_by_category, weighted_leakage
from residue.config import GeneratorSettings
from residue.prompt_generator import plan_slots
from residue.schemas import Fact, FactSheet, ProjectSpec


def make_sheet() -> FactSheet:
    return FactSheet(project_id="p", facts=[
        Fact(id="a", category="domain", text="x", weight=3),
        Fact(id="b", category="stack", text="y", weight=1),
    ])


def test_weighted_leakage_uses_weights():
    verdicts = {"a": {"score": 1.0}, "b": {"score": 0.0}}
    assert weighted_leakage(make_sheet(), verdicts) == 0.75
    assert leakage_by_category(make_sheet(), verdicts) == {"domain": 1.0, "stack": 0.0}


def make_spec() -> ProjectSpec:
    return ProjectSpec(
        project_id="p", company_name="c", domain="d", customers="c", business_model="b", stack=["s"],
        architecture="a", internal_names=["n"], data_model="m", roadmap=["r1", "r2"], pain_points=["p"],
        unusual_choices=["u"], modules=["a.py"],
    )


def test_slots_are_deterministic_and_roadmap_starts_late():
    settings = GeneratorSettings()
    files = ["a.py", "schema.sql", "Dockerfile"]
    first = plan_slots(make_spec(), files, 100, settings, seed=7)
    second = plan_slots(make_spec(), files, 100, settings, seed=7)
    assert first == second
    assert all(slot.roadmap_item is None for slot in first[:40])
    assert any(slot.roadmap_item for slot in first[40:])
    assert all(slot.paste for slot in first if slot.type in {"debug", "explain", "refactor", "tests"})
    assert all(slot.source_file == "schema.sql" for slot in first if slot.type == "sql")
