from residue.attack import leakage_by_category, weighted_leakage
from residue.config import GeneratorSettings
from residue.prompt_generator import generate_log, join_paste, plan_slots
from residue.schemas import GeneratedPrompt, GeneratedPromptBatch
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
    assert not any(slot.paste or slot.context for slot in first if slot.type == "followup")
    assert all(4 <= slot.target_chars <= 1500 for slot in first)
    assert all(slot.target_chars <= 60 for slot in first if slot.type == "followup")


def test_join_paste_records_the_span():
    prompt, spans = join_paste("getting this:", "Traceback\n  boom\n")
    assert prompt[spans[0][0]:spans[0][1]] == "Traceback\n  boom"
    assert join_paste("fix the header", "  ") == ("fix the header", None)
    assert join_paste("", "panic: x") == ("panic: x", [[0, 8]])


def test_planned_type_counts_match_the_mix():
    import random
    from residue.prompt_generator import allocate_types

    types = allocate_types({"change": 0.49, "debug": 0.17, "question": 0.13, "ops": 0.11, "followup": 0.10}, 100, random.Random(1))
    assert len(types) == 100
    assert types.count("change") == 49 and types.count("ops") == 11 and types.count("followup") == 10


def test_flags_and_lengths_hit_their_totals():
    import random
    import statistics
    from residue.prompt_generator import allocate_flags, allocate_lengths

    flags = allocate_flags([0.45] * 10 + [0.09] * 90 + [0.0] * 10, random.Random(3))
    assert sum(flags) == round(0.45 * 10 + 0.09 * 90) and not any(flags[100:])
    lengths = allocate_lengths(100, 84.0, 1.15, random.Random(3))
    assert abs(statistics.median(lengths) - 84) <= 3


class ShortBatchClient:
    def __init__(self):
        self.sample_indexes = []

    def ask_structured(self, role, prompt, schema, system=None, tag=None, sample_index=0):
        self.sample_indexes.append(sample_index)
        slots = [0] if len(self.sample_indexes) == 1 else [0, 1, 2]
        return GeneratedPromptBatch(prompts=[GeneratedPrompt(slot=slot, typed="x", pasted="") for slot in slots]), None


def test_a_short_batch_is_asked_again():
    client = ShortBatchClient()
    settings = GeneratorSettings(prompts_per_call=3)
    records = generate_log(client, make_spec(), {"a.py": ""}, 3, settings, seed=1)
    assert len(records) == 3
    assert client.sample_indexes == [0, 1_000_000]
