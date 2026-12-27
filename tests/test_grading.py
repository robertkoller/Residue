from collections import Counter

from residue.grading import cohen_kappa, confusion, pair_pool, sample_pairs
from residue.schemas import Fact, FactSheet

RECONSTRUCTION = {
    "domain": "d", "customers": "c", "business": "b", "stack": ["s"], "architecture": "a", "internal_names": ["n"],
    "data_model": "m", "roadmap": ["r"], "pain_points": ["p"], "other_details": [],
    "confidence": {name: 0.5 for name in ["domain", "customers", "business", "stack", "architecture", "internal_names",
                                          "data_model", "roadmap", "pain_points"]},
}


def make_sheet() -> FactSheet:
    categories = ["domain", "stack", "stack", "roadmap"]
    return FactSheet(project_id="p", facts=[Fact(id=f"f{index}", category=category, text="t", weight=1)
                                            for index, category in enumerate(categories)])


def test_pool_skips_zero_prompts_and_pairs_every_fact():
    rows = [{"n": 0, "reconstruction": RECONSTRUCTION}, {"n": 5, "reconstruction": RECONSTRUCTION},
            {"n": 10, "reconstruction": RECONSTRUCTION}]
    pool = pair_pool({"p": rows}, {"p": make_sheet()})
    assert len(pool) == 8
    assert {pair.n for pair in pool} == {5, 10}


def test_sample_spreads_categories_and_is_repeatable():
    rows = [{"n": n, "reconstruction": RECONSTRUCTION} for n in (5, 10, 25)]
    pool = pair_pool({"p": rows}, {"p": make_sheet()})
    chosen = sample_pairs(pool, 6, seed=1)
    assert Counter(pair.fact.category for pair in chosen) == {"domain": 2, "stack": 2, "roadmap": 2}
    assert [pair.pair_id for pair in chosen] == [pair.pair_id for pair in sample_pairs(pair_pool({"p": rows}, {"p": make_sheet()}), 6, seed=1)]


def test_kappa_matches_hand_computation():
    human = ["1", "1", "0", "0", "0.5", "1"]
    judge = ["1", "0.5", "0", "0", "0.5", "1"]
    # Observed 5/6. Expected: 1 is 3/6*2/6, 0.5 is 1/6*2/6, 0 is 2/6*2/6, total 12/36
    assert abs(cohen_kappa(human, judge) - (5 / 6 - 1 / 3) / (1 - 1 / 3)) < 1e-9
    assert cohen_kappa(human, human) == 1.0
    assert confusion(human, judge)["1"]["0.5"] == 1
