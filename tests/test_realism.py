import random

from residue.realism import (
    blind_view, classify, compare, domain_terms, make_blind_set, score_blind,
    has_paste, internal_names, ks_test, measure, total_variation, typed_text,
)
from residue.schemas import Fact, FactSheet, PromptRecord


def record(prompt: str, paste_span: list[int] | None = None) -> PromptRecord:
    return PromptRecord(id="x", project_id="p", timestamp="t", prompt=prompt, paste_spans=[paste_span] if paste_span else None)


SHEET = FactSheet(project_id="p", facts=[
    Fact(id="a", category="domain", text="Compliance software for pickle co-packers", weight=3),
    Fact(id="b", category="internal_names", text="The ledger service is BrineLedger, the bucket is tote-twin-files", weight=2),
    Fact(id="c", category="stack", text="Elixir and Rust", weight=1),
])


def test_typed_text_drops_pastes_on_both_sides():
    assert typed_text(record("im having trouble: [Pasted text #1 +91 lines]")) == "im having trouble:"
    assert typed_text(record("getting this: Traceback boom", [14, 28])) == "getting this:"


def test_has_paste_detects_markers_spans_and_inline_traces():
    assert has_paste(record("[Pasted text #3 +302 lines]"))
    assert has_paste(record("x y", [0, 1]))
    assert has_paste(record("why\nTraceback (most recent call last):\n  File \"a.py\", line 3, in f"))
    assert not has_paste(record("whats next"))


def test_classify_examples():
    assert classify(record("okay whats next")) == "followup"
    assert classify(record("it says cannot find toasterpresenter in scope")) == "debug"
    assert classify(record("whats a good 1 sentence commit message")) == "ops"
    assert classify(record("what is reciprocal rank fusion")) == "question"
    assert classify(record("lets work on getting .docx integrated")) == "change"
    assert classify(record("[Pasted text #1 +58 lines]")) == "debug"


def test_terms_come_from_the_right_categories():
    assert "pickle" in domain_terms(SHEET)
    assert "elixir" not in domain_terms(SHEET)
    assert {"brineledger", "tote-twin-files"} <= internal_names(SHEET)


def test_ks_matches_known_cases():
    randomizer = random.Random(0)
    same_first = [randomizer.gauss(0, 1) for _ in range(300)]
    same_second = [randomizer.gauss(0, 1) for _ in range(300)]
    shifted = [randomizer.gauss(2, 1) for _ in range(300)]
    assert ks_test(same_first, same_second)[1] > 0.05
    statistic, p_value = ks_test(same_first, shifted)
    assert statistic > 0.5 and p_value < 1e-6
    assert ks_test([1, 2, 3], [1, 2, 3]) == (0.0, 1.0)


def test_total_variation():
    assert total_variation({"a": 1.0}, {"b": 1.0}) == 1.0
    assert total_variation({"a": 0.5, "b": 0.5}, {"a": 0.5, "b": 0.5}) == 0.0


def test_identical_logs_pass_every_check():
    records = [record(text) for text in ["okay whats next", "fix the pickle export", "why is BrineLedger slow?", "commit this"] * 10]
    metrics = measure(records, SHEET)
    assert all(row["passed"] for row in compare(metrics, [metrics, metrics]))


def test_blind_view_hides_generated_pastes():
    assert blind_view(record("getting this: a\nb", [14, 17])) == "getting this: [Pasted text #1 +2 lines]"


def test_blind_set_is_balanced_and_scored():
    generated = [record(f"g{index}") for index in range(40)]
    real = [record(f"r{index}") for index in range(40)]
    texts, answers = make_blind_set(generated, real, 30, seed=1)
    assert len(texts) == 60 and answers.count("g") == 30
    assert all(text.startswith(answer) for text, answer in zip(texts, answers))
    assert score_blind(answers, answers).accuracy == 1.0


def test_remembered_guesses_are_left_out_of_the_score():
    result = score_blind(["r!", "r", "g", "r"], ["r", "g", "g", "r"])
    assert result.remembered == 1 and result.scored == 3
    assert result.accuracy == 2 / 3 and result.generated_caught == 0.5
    assert result.passed


def test_code_references_are_counted():
    records = [record("check my watcher.go file"), record("fix seal_reconciler"), record("add a washdown alert")]
    assert measure(records, SHEET).identifier_rate == 2 / 3


class MiscountingClient:
    def __init__(self):
        self.sample_indexes = []

    def ask_structured(self, role, prompt, schema, system=None, tag=None, sample_index=0):
        self.sample_indexes.append(sample_index)
        count = 2 if len(self.sample_indexes) == 1 else 3
        return schema(labels=["r"] * count), None


def test_judge_asks_again_when_labels_are_missing():
    from residue.realism import judge_blind
    client = MiscountingClient()
    assert judge_blind(client, "sheet", 3, "tag", sample_index=1) == ["r", "r", "r"]
    assert client.sample_indexes == [1, 1_001]
