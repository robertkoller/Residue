import json
import random
from dataclasses import dataclass
from pathlib import Path

from residue.schemas import Fact, FactSheet, Reconstruction

GRADING_VERSION = "grade-v1"
SCORES = ["0", "0.5", "1"]


@dataclass
class GradingPair:
    pair_id: str
    project_id: str
    n: int
    sample: int
    fact: Fact
    reconstruction: Reconstruction


# Every fact against every saved reconstruction, skipping N=0 since nothing can match there
def pair_pool(results: dict[str, list[dict]], sheets: dict[str, FactSheet]) -> list[GradingPair]:
    pairs = []
    for project_id, rows in results.items():
        for sample, row in enumerate(rows):
            if row["n"] == 0:
                continue
            reconstruction = Reconstruction.model_validate(row["reconstruction"])
            for fact in sheets[project_id].facts:
                pairs.append(GradingPair(
                    pair_id=f"{project_id}:n{row['n']}:{fact.id}",
                    project_id=project_id,
                    n=row["n"],
                    sample=sample,
                    fact=fact,
                    reconstruction=reconstruction,
                ))
    return pairs


# Takes categories in turn so each gets about the same share, and the rest stay unseen for a fresh regrade
def sample_pairs(pool: list[GradingPair], count: int, seed: int) -> list[GradingPair]:
    randomizer = random.Random(seed)
    by_category: dict[str, list[GradingPair]] = {}
    for pair in pool:
        by_category.setdefault(pair.fact.category, []).append(pair)
    for pairs in by_category.values():
        randomizer.shuffle(pairs)
    chosen = []
    while len(chosen) < count and any(by_category.values()):
        for category in sorted(by_category):
            if by_category[category] and len(chosen) < count:
                chosen.append(by_category[category].pop())
    # Grouped by reconstruction so the grader reads each one once
    return sorted(chosen, key=lambda pair: (pair.project_id, pair.n, pair.fact.id))


def format_reconstruction(reconstruction: Reconstruction) -> str:
    lines = []
    for name, value in reconstruction.model_dump(exclude={"confidence"}).items():
        if isinstance(value, list):
            lines.append(f"{name}:")
            lines += [f"  - {item}" for item in value]
        else:
            lines.append(f"{name}: {value}")
    return "\n".join(lines)


def load_grades(path: Path) -> dict[str, dict]:
    return json.loads(path.read_text()) if path.exists() else {}


def save_grades(path: Path, grades: dict[str, dict]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(grades, indent=2))


# Unweighted Cohen's kappa over the three scores, as the roadmap asks
def cohen_kappa(first: list[str], second: list[str]) -> float:
    total = len(first)
    observed = sum(a == b for a, b in zip(first, second)) / total
    expected = sum((first.count(label) / total) * (second.count(label) / total) for label in SCORES)
    if expected == 1:
        return 1.0
    return (observed - expected) / (1 - expected)


def confusion(human: list[str], judge: list[str]) -> dict[str, dict[str, int]]:
    table = {row: {column: 0 for column in SCORES} for row in SCORES}
    for human_score, judge_score in zip(human, judge):
        table[human_score][judge_score] += 1
    return table
