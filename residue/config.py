from pathlib import Path
from typing import Literal

import yaml
from dotenv import load_dotenv
from pydantic import BaseModel, ConfigDict, Field

PROJECT_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CONFIGURATION_PATH = PROJECT_ROOT / "configs" / "default.yaml"

Effort = Literal["low", "medium", "high", "xhigh", "max"]


class RoleSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    model: str
    max_tokens: int = 16000
    # Claude effort, or Gemini's thinking level
    effort: Effort | None = None
    # Gemini and Ollama only
    temperature: float | None = None
    # Ollama only, turns a thinking model's reasoning on or off
    think: bool | None = None


class LLMSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    cache_path: Path = Path("data/cache/llm.sqlite")
    usage_path: Path = Path("data/cache/usage.jsonl")
    max_concurrency: int = 4
    max_retries: int = 4
    refusal_fallback: bool = True
    # Hard stop for paid calls, counted from usage_path. None disables it
    budget_usd: float | None = None
    # The same for Gemini, counted only from estimated prices in usage_path
    gemini_budget_usd: float | None = None


class ExperimentSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    seed: int = 7
    n_values: list[int]
    dev_projects: list[str]
    test_projects: list[str]


# Style knobs for synthetic prompts, kept here so sensitivity runs only change the config
class GeneratorSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")

    # Each call resends the spec and code, so bigger batches cost less per prompt
    prompts_per_call: int = 40
    # Share of prompts that paste code, terminal output or an error
    paste_rate: float = 0.15
    # Share of prompts that mention the business in passing
    context_mention_rate: float = 0.10
    verbosity: Literal["terse", "normal", "chatty"] = "terse"
    # Roadmap work only shows up after this fraction of the log
    roadmap_start: float = 0.4
    roadmap_rate: float = 0.3
    # Target typed length is drawn from a log-normal fit to the real logs' length quantiles
    # The model writes about 70% of the length it's asked for, so this sits above the real median of 75
    length_median_chars: float = 84.0
    length_sigma: float = 1.15
    # Share of prompts that name a file, function or identifier, real logs are at about 10%
    identifier_rate: float = 0.10
    # Types and mix match the real Claude Code logs (decisions.md, 2026-11-20)
    type_mix: dict[str, float] = Field(default_factory=lambda: {
        "change": 0.49, "debug": 0.17, "question": 0.13, "ops": 0.11, "followup": 0.10,
    })


class Configuration(BaseModel):
    model_config = ConfigDict(extra="forbid")

    roles: dict[str, RoleSettings]
    llm: LLMSettings
    experiment: ExperimentSettings
    generator: GeneratorSettings = Field(default_factory=GeneratorSettings)

    def role(self, name: str) -> RoleSettings:
        if name not in self.roles:
            raise KeyError(f"Unknown role '{name}'. Known roles: {', '.join(sorted(self.roles))}")
        return self.roles[name]

    def resolve(self, path: Path) -> Path:
        if path.is_absolute():
            return path
        return PROJECT_ROOT / path


def load_configuration(path: Path | None = None) -> Configuration:
    load_dotenv(PROJECT_ROOT / ".env")
    with open(path or DEFAULT_CONFIGURATION_PATH) as file:
        raw = yaml.safe_load(file)
    return Configuration.model_validate(raw)
