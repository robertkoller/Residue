from residue.review import apply_review, fact_terms, gather_evidence, review_markdown
from residue.schemas import Fact, FactSheet, PromptRecord


def make_sheet() -> FactSheet:
    return FactSheet(project_id="p", facts=[
        Fact(id="a", category="domain", text="Kiln telemetry for lumber mills", weight=1, inferable_from=["kiln.ex", "gone.ex"]),
        Fact(id="b", category="internal_names", text="The billing engine is tally_ledger", weight=2, inferable_from=["gone.ex"]),
        Fact(id="c", category="stack", text="Runs Cobol mainframes", weight=1),
    ])


def make_record(text: str) -> PromptRecord:
    return PromptRecord(id="p_0001", project_id="p", timestamp="2026-01-05T09:00:00", type="change", prompt=text,
                        source_file="kiln.ex", mentions_context=False)


CODE = {"kiln.ex": "defmodule Kiln do # telemetry from lumber kilns\nend", "billing.ex": "tally_ledger = 1"}


def test_terms_include_identifiers():
    assert "tally_ledger" in fact_terms(make_sheet().facts[1])


def test_evidence_flags_what_a_reviewer_needs_to_see():
    records = [make_record("the lumber telemetry page is slow"), make_record("tally_ledger is off")]
    evidence = {item.fact.id: item for item in gather_evidence(make_sheet(), CODE, records)}

    assert evidence["a"].refs_found == ["kiln.ex"] and evidence["a"].refs_missing == ["gone.ex"]
    assert evidence["a"].prompt_hits == 1
    assert "weight 1, rubric says 3" in evidence["a"].flags
    assert evidence["b"].prompt_hits == 1
    assert "none of its listed files exist" in evidence["b"].flags
    assert "no term from it appears in the code" in evidence["c"].flags
    assert "no prompt in the log touches it (by itself not a reason to drop)" in evidence["c"].flags


def test_apply_review_drops_edits_and_fixes():
    decisions = {"a": {"action": "keep", "text": "Kiln drying telemetry"}, "b": {"action": "keep"}, "c": {"action": "drop"}}
    reviewed = apply_review(make_sheet(), decisions, CODE)

    assert [fact.id for fact in reviewed.facts] == ["a", "b"]
    assert reviewed.facts[0].text == "Kiln drying telemetry"
    assert reviewed.facts[0].weight == 3
    assert reviewed.facts[0].inferable_from == ["kiln.ex"]
    assert reviewed.facts[1].inferable_from == []


def test_review_markdown_lists_every_fact():
    decisions = {"a": {"action": "keep", "text": "new"}, "b": {"action": "keep", "note": "fine"}, "c": {"action": "drop"}}
    markdown = review_markdown("p", gather_evidence(make_sheet(), CODE, []), decisions)
    assert "2 facts kept, 1 dropped, 1 edited" in markdown
    assert "| c | stack | drop |" in markdown
    assert "now: new" in markdown
