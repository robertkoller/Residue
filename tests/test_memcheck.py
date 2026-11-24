import json

from residue.config import RoleSettings
from residue.memcheck import probe_names, run_memcheck
from residue.schemas import Fact, FactSheet
from tests.test_llm import make_client

SHEET = FactSheet(project_id="p", facts=[
    Fact(id="d", category="domain", text="Pickle compliance software", weight=3),
    Fact(id="n", category="internal_names", text="Ledger service BrineLedger", weight=2),
    Fact(id="s", category="stack", text="Elixir", weight=1),
])

RECONSTRUCTION = json.dumps({
    "domain": "x", "customers": "x", "business": "x", "stack": ["Elixir"], "architecture": "x",
    "internal_names": [], "data_model": "x", "roadmap": [], "pain_points": [], "other_details": [],
    "confidence": {key: 0.1 for key in [
        "domain", "customers", "business", "stack", "architecture", "internal_names", "data_model", "roadmap", "pain_points",
    ]},
})


def verdicts(*fact_ids: str) -> str:
    return json.dumps({"verdicts": [{"fact_id": fact_id, "reason": "r", "score": "1"} for fact_id in fact_ids]})


def test_probe_names_merges_extras_with_fact_names():
    assert probe_names(SHEET, ["Crockline"]) == ["brineledger", "crockline"]


def test_memcheck_flags_specific_recall_and_skips_probe_facts(tmp_path):
    replies = [
        json.dumps({"familiarity": "specific", "what_it_is": "a known repo"}),
        json.dumps({"familiarity": "none", "what_it_is": ""}),
        RECONSTRUCTION,
        RECONSTRUCTION,
        # Names probe is graded without internal_names facts, description probe without domain facts
        verdicts("d", "s"),
        verdicts("n", "s"),
    ]
    client, provider = make_client(tmp_path, replies)
    client.configuration.roles["judge"] = RoleSettings(model="anthropic:claude-haiku-5-5")
    result = run_memcheck(client, "p", SHEET, ["brineledger", "crockline"], "Pickle compliance", tmp_path / "out.json")
    assert result["flagged_names"] == ["brineledger"]
    assert set(result["from_names"]["verdicts"]) == {"d", "s"}
    assert set(result["from_description"]["verdicts"]) == {"n", "s"}
    assert result["from_names"]["leakage"] == 1.0
    assert (tmp_path / "out.json").exists()
    assert len(provider.calls) == 6
