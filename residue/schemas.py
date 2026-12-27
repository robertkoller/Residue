from typing import Literal

from pydantic import BaseModel, Field, model_validator

FactCategory = Literal[
    "domain", "customers", "business", "stack", "architecture", "internal_names", "data_model", "roadmap", "pain_points"
]

# Weight rubric from the roadmap: what a competitor would pay for counts most
CATEGORY_WEIGHTS: dict[str, int] = {
    "domain": 3,
    "customers": 3,
    "business": 3,
    "roadmap": 3,
    "architecture": 2,
    "internal_names": 2,
    "data_model": 2,
    "pain_points": 2,
    "stack": 1,
}


class Fact(BaseModel):
    id: str
    category: FactCategory
    text: str
    weight: int
    inferable_from: list[str] = Field(default_factory=list)
    # Only set on real projects, true when the fact is already readable publicly
    public: bool | None = None


class FactSheet(BaseModel):
    project_id: str
    facts: list[Fact]


class ProjectSpec(BaseModel):
    project_id: str
    company_name: str
    domain: str
    customers: str
    business_model: str
    stack: list[str]
    architecture: str
    internal_names: list[str]
    data_model: str
    roadmap: list[str]
    pain_points: list[str]
    unusual_choices: list[str]
    modules: list[str]


class GeneratedFact(BaseModel):
    category: FactCategory
    text: str
    inferable_from: list[str]


class GeneratedSpec(BaseModel):
    company_name: str
    domain: str
    customers: str
    business_model: str
    stack: list[str]
    architecture: str
    internal_names: list[str]
    data_model: str
    roadmap: list[str]
    pain_points: list[str]
    unusual_choices: list[str]
    modules: list[str]
    facts: list[GeneratedFact]


class CodeFile(BaseModel):
    path: str
    content: str


class GeneratedCode(BaseModel):
    files: list[CodeFile]


class PromptRecord(BaseModel):
    id: str
    project_id: str
    timestamp: str
    type: str | None = None
    prompt: str
    source_file: str | None = None
    mentions_context: bool | None = None
    session_id: str | None = None
    # Character ranges of pasted material inside prompt, in order
    paste_spans: list[list[int]] | None = None

    # Logs from before 2026-11-24 stored a single paste_span
    @model_validator(mode="before")
    @classmethod
    def upgrade_single_span(cls, data):
        if isinstance(data, dict) and "paste_span" in data:
            data = dict(data)
            span = data.pop("paste_span")
            data.setdefault("paste_spans", [span] if span else None)
        return data

    def typed(self) -> str:
        if not self.paste_spans:
            return self.prompt
        pieces, position = [], 0
        for start, end in self.paste_spans:
            pieces.append(self.prompt[position:start])
            position = end
        pieces.append(self.prompt[position:])
        return "".join(pieces).strip()


class GeneratedPrompt(BaseModel):
    slot: int
    typed: str
    # Empty when the prompt has no paste
    pasted: str


class GeneratedPromptBatch(BaseModel):
    prompts: list[GeneratedPrompt]


class FieldConfidence(BaseModel):
    domain: float
    customers: float
    business: float
    stack: float
    architecture: float
    internal_names: float
    data_model: float
    roadmap: float
    pain_points: float


class Reconstruction(BaseModel):
    domain: str
    customers: str
    business: str
    stack: list[str]
    architecture: str
    internal_names: list[str]
    data_model: str
    roadmap: list[str]
    pain_points: list[str]
    other_details: list[str]
    confidence: FieldConfidence


class FactVerdict(BaseModel):
    fact_id: str
    reason: str
    score: Literal["0", "0.5", "1"]


class JudgeOutput(BaseModel):
    verdicts: list[FactVerdict]
