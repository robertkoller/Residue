import math
import random
import re
import statistics
from collections import Counter
from dataclasses import dataclass, field

from residue.schemas import FactSheet, PromptRecord

REALISM_VERSION = "realism-v1"

# Claude Code stores long pastes as this placeholder, so real prompts often show only the marker
PASTE_PLACEHOLDER = re.compile(r"\[Pasted text #\d+[^\]]*\]")
CODE_LINE = re.compile(
    r"^\s*(?:def |class |func |fn |defp? |import |from \S+ import|const |let |var |return |if .*[:{]$|\}|\)|#include)"
    r"|Traceback|^\s*at \S+\(|Error:|error\[|panic:|^\S+@\S+ \S+ % |^\s*File \".*\", line \d+",
    re.MULTILINE,
)

PROMPT_TYPES = ["followup", "debug", "question", "ops", "change"]

FOLLOWUP = re.compile(
    r"^(?:ok(?:ay)?|yes|yea|yeah|sure|nice|great|perfect|cool|do it|go ahead|continue|keep going|proceed|lets? go)\b"
    r"|\bwhats? next\b|\bnext steps?\b|^(?:do|run|try) (?:it|that|this|them|those|all)\b",
    re.IGNORECASE,
)
DEBUG = re.compile(
    r"\b(?:error|errors|bug|bugs|broken|crash\w*|fail\w*|not working|isn'?t working|doesn'?t work|dont work|wont|won'?t|"
    r"cannot|can'?t|stuck|wrong|issue|exception|traceback|panic)\b",
    re.IGNORECASE,
)
OPS = re.compile(
    r"\b(?:commit|push|merge|branch|deploy\w*|readme|docs?|/update-docs|memory|env|\.env|docker\w*|ci|install\w*|domain|dns|"
    r"billing|stripe|api key)\b",
    re.IGNORECASE,
)
QUESTION = re.compile(
    r"^(?:why|what|whats|how|hows|does|do you|is|are|can you explain|should|would|which|where|when|explain)\b|\?\s*$",
    re.IGNORECASE,
)

STOPWORDS = set("""
a about above after again against all also an and any are as at be because been before being below between both but by
can could did do does doing down during each few for from further had has have having here how if in into is it its itself
just more most no nor not now of off on once only or other out over own same so some such than that the their them then
there these they this those through to too under until up very was we were what when where which while who whom why will
with would you your yours via per one two three every only without within across using used uses based like many much
than still even into onto upon whose ships shipped keeps kept makes made built runs run instead rather already later
""".split())

# Words that show up in any coding conversation and so say nothing about the business
GENERIC_TERMS = set("""
app apps application code data database server client users user file files function functions service services system
systems feature features model models build api apis local cloud default support project projects product products team
tool tools test tests page pages version versions query queries value values account accounts error errors start
""".split())

# A file name or code-style identifier anywhere in the typed text
CODE_REFERENCE = re.compile(
    r"\b[\w\-]+\.(?:go|swift|ts|tsx|js|jsx|py|rs|ex|exs|rb|java|kt|sql|sh|md|yaml|yml|toml|json)\b"
    r"|\b[a-z][a-z0-9]*_[a-z0-9_]+\b|\b[a-z]+[A-Z]\w*\b|\b[A-Z][a-z0-9]+[A-Z]\w*\b"
)

IDENTIFIER = re.compile(r"\b(?:[A-Z][a-z0-9]+[A-Z]\w*|[a-z0-9]+(?:[_\-][a-z0-9]+)+|[A-Z][A-Z0-9]*_[A-Z0-9_]+|[a-z]+[A-Z]\w*)\b")

DOMAIN_CATEGORIES = {"domain", "customers", "business", "roadmap"}


def strip_pastes(text: str) -> str:
    return PASTE_PLACEHOLDER.sub("", text).strip()


# Typed text is what the developer wrote themselves, with any paste removed
def typed_text(record: PromptRecord) -> str:
    text = record.prompt
    if record.paste_span:
        start, end = record.paste_span
        text = text[:start] + text[end:]
    return strip_pastes(text)


def has_paste(record: PromptRecord) -> bool:
    if record.paste_span or PASTE_PLACEHOLDER.search(record.prompt):
        return True
    return len(CODE_LINE.findall(record.prompt)) >= 2


# Same rules for real and generated prompts, so the comparison is fair even where a rule misfires
def classify(record: PromptRecord) -> str:
    text = typed_text(record)
    if not text and has_paste(record):
        return "debug"
    if len(text) <= 80 and FOLLOWUP.search(text):
        return "followup"
    if DEBUG.search(text) or (has_paste(record) and len(text) < 40):
        return "debug"
    if OPS.search(text):
        return "ops"
    if QUESTION.search(text):
        return "question"
    return "change"


def domain_terms(sheet: FactSheet) -> set[str]:
    terms = set()
    for fact in sheet.facts:
        if fact.category not in DOMAIN_CATEGORIES:
            continue
        for word in re.findall(r"[A-Za-z][A-Za-z\-]{4,}", fact.text):
            word = word.lower().strip("-")
            if word not in STOPWORDS and word not in GENERIC_TERMS:
                terms.add(word)
    return terms


def internal_names(sheet: FactSheet) -> set[str]:
    names = set()
    for fact in sheet.facts:
        if fact.category == "internal_names":
            names.update(match.lower() for match in IDENTIFIER.findall(fact.text) if len(match) >= 4)
    return names


def mentions_any(text: str, terms: set[str]) -> bool:
    words = set(re.findall(r"[a-z0-9][a-z0-9_\-]*", text.lower()))
    return bool(words & terms)


@dataclass
class LogMetrics:
    count: int
    median_length: float
    lengths: list[int] = field(repr=False)
    paste_rate: float
    domain_term_rate: float
    internal_name_rate: float
    identifier_rate: float
    type_mix: dict[str, float]


def measure(records: list[PromptRecord], sheet: FactSheet) -> LogMetrics:
    terms = domain_terms(sheet)
    names = internal_names(sheet)
    lengths = [len(typed_text(record)) for record in records]
    types = Counter(classify(record) for record in records)
    count = len(records)
    return LogMetrics(
        count=count,
        median_length=statistics.median(lengths),
        lengths=lengths,
        paste_rate=sum(has_paste(record) for record in records) / count,
        domain_term_rate=sum(mentions_any(typed_text(record), terms) for record in records) / count,
        internal_name_rate=sum(mentions_any(typed_text(record), names) for record in records) / count,
        identifier_rate=sum(bool(CODE_REFERENCE.search(typed_text(record))) for record in records) / count,
        type_mix={name: types[name] / count for name in PROMPT_TYPES},
    )


# Two-sample Kolmogorov-Smirnov statistic with the asymptotic p-value
def ks_test(first: list[float], second: list[float]) -> tuple[float, float]:
    first, second = sorted(first), sorted(second)
    size_first, size_second = len(first), len(second)
    index_first = index_second = 0
    statistic = 0.0
    while index_first < size_first and index_second < size_second:
        value = min(first[index_first], second[index_second])
        while index_first < size_first and first[index_first] <= value:
            index_first += 1
        while index_second < size_second and second[index_second] <= value:
            index_second += 1
        statistic = max(statistic, abs(index_first / size_first - index_second / size_second))
    effective = math.sqrt(size_first * size_second / (size_first + size_second))
    scaled = (effective + 0.12 + 0.11 / effective) * statistic
    if scaled < 1e-8:
        return statistic, 1.0
    # The alternating series only converges for large values, so small ones use the complementary form
    if scaled < 1.18:
        tail = sum(math.exp(-((2 * term - 1) ** 2) * math.pi ** 2 / (8 * scaled * scaled)) for term in range(1, 101))
        p_value = 1 - math.sqrt(2 * math.pi) / scaled * tail
    else:
        p_value = 2 * sum((-1) ** (term - 1) * math.exp(-2 * term * term * scaled * scaled) for term in range(1, 101))
    return statistic, min(max(p_value, 0.0), 1.0)


def total_variation(first: dict[str, float], second: dict[str, float]) -> float:
    return 0.5 * sum(abs(first.get(name, 0.0) - second.get(name, 0.0)) for name in set(first) | set(second))


def rate_passes(generated: float, real: float, relative: float, absolute: float) -> bool:
    return abs(generated - real) <= max(relative * real, absolute)


@dataclass
class Thresholds:
    median_relative: float = 0.25
    ks_p_value: float = 0.05
    rate_relative: float = 0.25
    rate_absolute: float = 0.05
    type_mix_distance: float = 0.15


# Real metrics are pooled by averaging each real project, so the bigger log doesn't dominate
def pool(real: list[LogMetrics]) -> dict:
    return {
        "median_length": statistics.mean(metrics.median_length for metrics in real),
        "lengths": [length for metrics in real for length in metrics.lengths],
        "paste_rate": statistics.mean(metrics.paste_rate for metrics in real),
        "domain_term_rate": statistics.mean(metrics.domain_term_rate for metrics in real),
        "internal_name_rate": statistics.mean(metrics.internal_name_rate for metrics in real),
        "identifier_rate": statistics.mean(metrics.identifier_rate for metrics in real),
        "type_mix": {name: statistics.mean(metrics.type_mix[name] for metrics in real) for name in PROMPT_TYPES},
    }


def compare(generated: LogMetrics, real: list[LogMetrics], thresholds: Thresholds = Thresholds()) -> list[dict]:
    reference = pool(real)
    statistic, p_value = ks_test(generated.lengths, reference["lengths"])
    rows = [
        {
            "metric": "median typed length",
            "generated": generated.median_length,
            "real": reference["median_length"],
            "passed": abs(generated.median_length - reference["median_length"])
            <= thresholds.median_relative * reference["median_length"],
        },
        {"metric": "length KS p-value", "generated": p_value, "real": None, "statistic": statistic,
         "passed": p_value > thresholds.ks_p_value},
    ]
    for name in ["paste_rate", "domain_term_rate", "internal_name_rate", "identifier_rate"]:
        value = getattr(generated, name)
        rows.append({
            "metric": name.replace("_", " "),
            "generated": value,
            "real": reference[name],
            "passed": rate_passes(value, reference[name], thresholds.rate_relative, thresholds.rate_absolute),
        })
    distance = total_variation(generated.type_mix, reference["type_mix"])
    rows.append({
        "metric": "type mix distance",
        "generated": distance,
        "real": None,
        "passed": distance <= thresholds.type_mix_distance,
    })
    return rows


# Shows a paste the way Claude Code's history does, so pastes can't give away which side a prompt came from
def blind_view(record: PromptRecord) -> str:
    text = record.prompt
    if record.paste_span:
        start, end = record.paste_span
        lines = text[start:end].count("\n") + 1
        text = text[:start] + f"[Pasted text #1 +{lines} lines]" + text[end:]
    return " ".join(text.split())


def make_blind_set(
    generated: list[PromptRecord], real: list[PromptRecord], size: int, seed: int
) -> tuple[list[str], list[str]]:
    randomizer = random.Random(seed)
    items = [(blind_view(record), "g") for record in randomizer.sample(generated, size)]
    items += [(blind_view(record), "r") for record in randomizer.sample(real, size)]
    randomizer.shuffle(items)
    return [text for text, _ in items], [label for _, label in items]


def score_blind(guesses: list[str], answers: list[str]) -> float:
    return sum(guess == answer for guess, answer in zip(guesses, answers, strict=True)) / len(answers)
