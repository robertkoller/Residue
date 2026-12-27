import json
from pathlib import Path
from types import SimpleNamespace

import anthropic
import pytest
from pydantic import BaseModel

from residue.config import Configuration, ExperimentSettings, LLMSettings, RoleSettings
from residue.llm import (
    AnthropicProvider,
    BudgetExceeded,
    LLMClient,
    LLMError,
    LLMRefusal,
    LLMTruncated,
    LLMRequest,
    Message,
    ProviderResponse,
    estimate_cost,
    split_model_spec,
)


class FakeProvider:
    def __init__(self, replies: list[str]):
        self.replies = list(replies)
        self.calls: list[tuple[str, LLMRequest]] = []

    def complete(self, model_name: str, request: LLMRequest) -> ProviderResponse:
        self.calls.append((model_name, request))
        return ProviderResponse(
            text=self.replies.pop(0),
            served_model=model_name,
            input_tokens=1_000,
            output_tokens=500,
            stop_reason="end_turn",
        )


class Reconstruction(BaseModel):
    domain: str
    stack: list[str]


def make_configuration(tmp_path: Path) -> Configuration:
    return Configuration(
        roles={
            "adversary": RoleSettings(model="anthropic:claude-opus-5-5", effort="high"),
            "local": RoleSettings(model="ollama:qwen3:8b", temperature=0.0, think=False),
        },
        llm=LLMSettings(cache_path=tmp_path / "cache.sqlite", usage_path=tmp_path / "usage.jsonl"),
        experiment=ExperimentSettings(n_values=[5], dev_projects=[], test_projects=[]),
    )


def make_client(tmp_path: Path, replies: list[str], provider_name: str = "anthropic") -> tuple[LLMClient, FakeProvider]:
    provider = FakeProvider(replies)
    return LLMClient(make_configuration(tmp_path), providers={provider_name: provider}), provider


def read_usage(tmp_path: Path) -> list[dict]:
    return [json.loads(line) for line in (tmp_path / "usage.jsonl").read_text().splitlines()]


def test_split_model_spec_keeps_ollama_tag():
    assert split_model_spec("ollama:qwen3:8b") == ("ollama", "qwen3:8b")
    assert split_model_spec("anthropic:claude-opus-5-5") == ("anthropic", "claude-opus-5-5")
    with pytest.raises(ValueError):
        split_model_spec("claude-opus-5-5")


def test_second_identical_call_hits_cache(tmp_path):
    client, provider = make_client(tmp_path, ["first"])
    first = client.ask("adversary", "hello")
    second = client.ask("adversary", "hello")

    assert first.text == second.text == "first"
    assert len(provider.calls) == 1
    assert (first.cached, second.cached) == (False, True)
    usage = read_usage(tmp_path)
    assert usage[0]["cost_usd"] == pytest.approx((1_000 * 4 + 500 * 20) / 1_000_000)
    assert usage[1]["cost_usd"] == 0.0


def test_cache_survives_a_new_client(tmp_path):
    client, _ = make_client(tmp_path, ["persisted"])
    client.ask("adversary", "hello")
    fresh_client, fresh_provider = make_client(tmp_path, [])
    assert fresh_client.ask("adversary", "hello").cached
    assert fresh_provider.calls == []


def test_different_prompt_or_sample_index_misses_cache(tmp_path):
    client, provider = make_client(tmp_path, ["a", "b", "c"])
    client.ask("adversary", "hello")
    client.ask("adversary", "goodbye")
    client.complete(client.build_request("adversary", "hello", sample_index=1))
    assert len(provider.calls) == 3


def test_role_settings_reach_the_provider(tmp_path):
    client, provider = make_client(tmp_path, ["ok"], provider_name="ollama")
    client.ask("local", "hi", system="be terse")
    model_name, request = provider.calls[0]
    assert model_name == "qwen3:8b"
    assert request.system == "be terse"
    assert (request.temperature, request.think) == (0.0, False)


def test_structured_output_parses_into_schema(tmp_path):
    reply = json.dumps({"domain": "veterinary scheduling", "stack": ["FastAPI", "PostgreSQL"]})
    client, provider = make_client(tmp_path, [reply])
    reconstruction, _ = client.ask_structured("adversary", "guess", Reconstruction)

    assert reconstruction.stack == ["FastAPI", "PostgreSQL"]
    assert provider.calls[0][1].schema_["properties"].keys() == {"domain", "stack"}


def test_invalid_json_is_not_cached_and_is_retried(tmp_path):
    good = json.dumps({"domain": "x", "stack": []})
    client, provider = make_client(tmp_path, ["not json", good])
    reconstruction, _ = client.ask_structured("adversary", "guess", Reconstruction)

    assert reconstruction.domain == "x"
    assert len(provider.calls) == 2
    assert provider.calls[1][1].sample_index == 10_000


def test_schema_mismatch_is_retried(tmp_path):
    good = json.dumps({"domain": "x", "stack": []})
    client, provider = make_client(tmp_path, [json.dumps({"domain": "x"}), good])
    reconstruction, _ = client.ask_structured("adversary", "guess", Reconstruction)
    assert reconstruction.stack == []
    assert len(provider.calls) == 2


def test_cost_estimates():
    # Haiku 5.5 is billed at a higher rate once the prompt passes 100K tokens
    assert estimate_cost("anthropic", "claude-haiku-5-5", 50_000, 0) == pytest.approx(0.005)
    assert estimate_cost("anthropic", "claude-haiku-5-5", 200_000, 0) == pytest.approx(0.10)
    assert estimate_cost("ollama", "qwen3:8b", 5_000, 5_000) == 0.0
    assert estimate_cost("gemini", "anything", 5_000, 5_000) is None


class FakeStream:
    def __init__(self, message):
        self.message = message

    def __enter__(self):
        return self

    def __exit__(self, *exception):
        return False

    def get_final_message(self):
        return self.message


def make_anthropic_provider(message, refusal_fallback: bool) -> tuple[AnthropicProvider, dict]:
    captured: dict = {}

    def stream(**parameters):
        captured.update(parameters)
        return FakeStream(message)

    provider = object.__new__(AnthropicProvider)
    provider.anthropic = anthropic
    provider.refusal_fallback = refusal_fallback
    provider.max_retries = 0
    provider.transport_errors = ()
    provider.client = SimpleNamespace(
        messages=SimpleNamespace(stream=stream),
        beta=SimpleNamespace(messages=SimpleNamespace(stream=stream)),
    )
    return provider, captured


def make_message(stop_reason: str = "end_turn", text: str = "{}", model: str = "claude-opus-5-5"):
    return SimpleNamespace(
        stop_reason=stop_reason,
        stop_details=None,
        content=[SimpleNamespace(type="thinking", thinking=""), SimpleNamespace(type="text", text=text)],
        model=model,
        usage=SimpleNamespace(input_tokens=10, output_tokens=5),
        _request_id="request_test",
    )


def test_anthropic_request_shape():
    provider, captured = make_anthropic_provider(make_message(), refusal_fallback=True)
    request = LLMRequest(
        model="anthropic:claude-opus-5-5",
        messages=[Message(role="user", content="hi")],
        effort="high",
        schema_=Reconstruction.model_json_schema(),
    )
    response = provider.complete("claude-opus-5-5", request)

    assert response.text == "{}"
    assert captured["thinking"] == {"type": "adaptive"}
    assert captured["output_config"]["effort"] == "high"
    assert captured["output_config"]["format"]["schema"]["additionalProperties"] is False
    assert captured["fallbacks"] == "default"
    assert "temperature" not in captured


def test_haiku_skips_fallback():
    provider, captured = make_anthropic_provider(make_message(model="claude-haiku-5-5"), refusal_fallback=True)
    request = LLMRequest(model="anthropic:claude-haiku-5-5", messages=[Message(role="user", content="hi")])
    provider.complete("claude-haiku-5-5", request)
    assert "fallbacks" not in captured


def test_refusal_raises_and_is_not_cached(tmp_path):
    provider, _ = make_anthropic_provider(make_message(stop_reason="refusal"), refusal_fallback=False)
    client = LLMClient(make_configuration(tmp_path), providers={"anthropic": provider})
    with pytest.raises(LLMRefusal):
        client.ask("adversary", "hi")
    assert client.cache.get(client.build_request("adversary", "hi").cache_key()) is None


def test_unknown_provider_errors(tmp_path):
    client, _ = make_client(tmp_path, [])
    with pytest.raises(ValueError):
        client.complete(LLMRequest(model="openai:gpt", messages=[Message(role="user", content="hi")]))


def test_invalid_json_without_retry_raises(tmp_path):
    client, _ = make_client(tmp_path, ["nope"])
    request = client.build_request("adversary", "x", schema=Reconstruction)
    with pytest.raises(LLMError):
        client.complete(request)


def make_budget_client(tmp_path: Path, budget: float, replies: list[str], provider_name: str = "anthropic"):
    configuration = make_configuration(tmp_path)
    configuration.llm.budget_usd = budget
    provider = FakeProvider(replies)
    return LLMClient(configuration, providers={provider_name: provider}), provider


def test_budget_blocks_paid_calls_once_spent(tmp_path):
    # Each fake Opus call costs $0.014, so the second call crosses a $0.02 budget and the third is blocked
    client, provider = make_budget_client(tmp_path, 0.02, ["a", "b", "c"])
    client.ask("adversary", "one")
    client.ask("adversary", "two")
    with pytest.raises(BudgetExceeded):
        client.ask("adversary", "three")
    assert len(provider.calls) == 2


def test_budget_still_serves_cache_hits(tmp_path):
    client, _ = make_budget_client(tmp_path, 0.01, ["a"])
    client.ask("adversary", "one")
    assert client.ask("adversary", "one").cached


def test_budget_ignores_local_calls(tmp_path):
    client, _ = make_budget_client(tmp_path, 0.0, ["a"], provider_name="ollama")
    assert client.ask("local", "one").text == "a"


def test_budget_counts_spend_from_earlier_runs(tmp_path):
    client, _ = make_budget_client(tmp_path, 0.01, ["a"])
    client.ask("adversary", "one")
    fresh_client, fresh_provider = make_budget_client(tmp_path, 0.01, [])
    with pytest.raises(BudgetExceeded):
        fresh_client.ask("adversary", "two")
    assert fresh_provider.calls == []


class TruncatingProvider:
    def complete(self, model_name: str, request: LLMRequest) -> ProviderResponse:
        raise LLMTruncated("hit max_tokens", input_tokens=1_000, output_tokens=32_000)


def test_truncated_calls_still_count_toward_spend(tmp_path):
    client = LLMClient(make_configuration(tmp_path), providers={"anthropic": TruncatingProvider()})
    with pytest.raises(LLMTruncated):
        client.ask("adversary", "hi")
    assert client.usage.total_spent > 0
    with pytest.raises(LLMTruncated):
        client.ask("adversary", "hi")


def test_anthropic_stream_retries_a_stalled_read(monkeypatch):
    import httpx
    from residue.llm import AnthropicProvider, ProviderResponse

    monkeypatch.setattr("time.sleep", lambda seconds: None)
    provider = AnthropicProvider(max_retries=2, refusal_fallback=False)
    calls = []

    def stream_once(model_name, request, parameters):
        calls.append(model_name)
        if len(calls) == 1:
            raise httpx.ReadTimeout("stalled")
        return ProviderResponse(text="ok", served_model=model_name, input_tokens=1, output_tokens=1, stop_reason="end_turn")

    monkeypatch.setattr(provider, "stream_once", stream_once)
    request = LLMRequest(model="claude-haiku-5-5", messages=[Message(role="user", content="hi")], max_tokens=10)
    assert provider.complete("claude-haiku-5-5", request).text == "ok"
    assert len(calls) == 2


def test_every_effort_has_a_gemini_thinking_level():
    from typing import get_args
    from residue.config import Effort
    from residue.llm import GEMINI_THINKING_LEVELS
    assert set(GEMINI_THINKING_LEVELS) == set(get_args(Effort))


def test_gemini_has_its_own_budget(tmp_path):
    configuration = make_configuration(tmp_path)
    configuration.roles["generator"] = RoleSettings(model="gemini:gemini-4-hydrogen")
    configuration.llm.budget_usd = 100.0
    configuration.llm.gemini_budget_usd = 0.001
    gemini, anthropic_provider = FakeProvider(["a", "b"]), FakeProvider(["c"])
    client = LLMClient(configuration, providers={"gemini": gemini, "anthropic": anthropic_provider})
    client.ask("generator", "one")
    with pytest.raises(BudgetExceeded):
        client.ask("generator", "two")
    assert client.ask("adversary", "three").text == "c"
    assert estimate_cost("gemini", "gemini-4-hydrogen", 1_000_000, 0) == pytest.approx(0.90)
