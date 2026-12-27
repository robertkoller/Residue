# One client for Anthropic, Gemini and Ollama, with a disk cache and a usage log.
# Every call goes through LLMClient.complete so that reruns are free and costs are tracked
import hashlib
import json
import os
import sqlite3
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Literal, Protocol, TypeVar

import httpx
from pydantic import BaseModel, ValidationError

from residue.config import Configuration, Effort, RoleSettings

ModelT = TypeVar("ModelT", bound=BaseModel)


class Message(BaseModel):
    role: Literal["user", "assistant"]
    content: str


class LLMRequest(BaseModel):
    model: str
    messages: list[Message]
    system: str | None = None
    max_tokens: int = 16000
    effort: Effort | None = None
    temperature: float | None = None
    think: bool | None = None
    schema_: dict[str, Any] | None = None
    # Changes the cache key so the same prompt can be sampled more than once
    sample_index: int = 0

    def cache_key(self) -> str:
        canonical = json.dumps(self.model_dump(mode="json"), sort_keys=True, separators=(",", ":"))
        return hashlib.sha256(canonical.encode()).hexdigest()


class LLMResult(BaseModel):
    text: str
    model: str
    # Differs from model when a refusal fallback answered instead
    served_model: str
    input_tokens: int
    output_tokens: int
    cost_usd: float | None
    stop_reason: str
    cached: bool = False

    def parsed(self) -> Any:
        return json.loads(self.text)


class LLMError(Exception):
    pass


# Failed calls still bill their tokens, so these carry the counts for the usage log
class PaidFailure(LLMError):
    def __init__(self, message: str, input_tokens: int = 0, output_tokens: int = 0):
        super().__init__(message)
        self.input_tokens = input_tokens
        self.output_tokens = output_tokens


class LLMRefusal(PaidFailure):
    pass


class LLMTruncated(PaidFailure):
    pass


class BudgetExceeded(LLMError):
    pass


@dataclass
class ProviderResponse:
    text: str
    served_model: str
    input_tokens: int
    output_tokens: int
    stop_reason: str


class Provider(Protocol):
    def complete(self, model_name: str, request: LLMRequest) -> ProviderResponse: ...


# Dollars per million tokens as (input, output). Cache pricing is ignored for now
ANTHROPIC_PRICES: dict[str, tuple[float, float]] = {
    "claude-opus-5-5": (4.00, 20.00),
    "claude-sonnet-5-5": (2.00, 10.00),
    "claude-haiku-5-5": (0.10, 0.50),
}
HAIKU_LONG_PROMPT_PRICES = (0.50, 2.50)
# Fitted from AI Studio billing on 2026-12-08, not a published price: $1.64 for 134k in and 167k out, then $0.46 for 106k in and 40k out.
# Output includes thinking tokens
GEMINI_PRICES: dict[str, tuple[float, float]] = {
    "gemini-4-hydrogen": (0.90, 9.00),
}
HAIKU_LONG_PROMPT_THRESHOLD = 100_000

# Claude models that accept the server-side refusal fallback
FALLBACK_MODEL_PREFIXES = ("claude-opus-5", "claude-sonnet-5-5", "claude-fable-5")


def split_model_spec(spec: str) -> tuple[str, str]:
    # Only the first colon separates the provider, since Ollama tags contain colons
    provider, separator, model_name = spec.partition(":")
    if not separator or not model_name:
        raise ValueError(f"Model spec '{spec}' must look like 'provider:model'")
    return provider, model_name


def estimate_cost(provider: str, model_name: str, input_tokens: int, output_tokens: int) -> float | None:
    if provider == "ollama":
        return 0.0
    if provider == "gemini" and model_name in GEMINI_PRICES:
        input_price, output_price = GEMINI_PRICES[model_name]
        return (input_tokens * input_price + output_tokens * output_price) / 1_000_000
    if provider != "anthropic" or model_name not in ANTHROPIC_PRICES:
        return None
    input_price, output_price = ANTHROPIC_PRICES[model_name]
    if model_name == "claude-haiku-5-5" and input_tokens > HAIKU_LONG_PROMPT_THRESHOLD:
        input_price, output_price = HAIKU_LONG_PROMPT_PRICES
    return (input_tokens * input_price + output_tokens * output_price) / 1_000_000


# The SDKs send through httpx or httpx2 depending on version, and their timeouts are separate classes
def transport_error_types() -> tuple[type[Exception], ...]:
    transport_errors: list[type[Exception]] = [httpx.TransportError]
    try:
        import httpx2
        transport_errors.append(httpx2.TransportError)
    except ImportError:
        pass
    return tuple(transport_errors)


class AnthropicProvider:
    def __init__(self, max_retries: int, refusal_fallback: bool):
        import anthropic

        self.anthropic = anthropic
        self.client = anthropic.Anthropic(max_retries=max_retries)
        self.refusal_fallback = refusal_fallback
        self.max_retries = max_retries
        self.transport_errors = transport_error_types() + (anthropic.APIConnectionError,)

    def complete(self, model_name: str, request: LLMRequest) -> ProviderResponse:
        output_config: dict[str, Any] = {}
        if request.effort:
            output_config["effort"] = request.effort
        if request.schema_:
            output_config["format"] = {
                "type": "json_schema",
                "schema": self.anthropic.transform_schema(request.schema_),
            }

        parameters: dict[str, Any] = {
            "model": model_name,
            "max_tokens": request.max_tokens,
            "messages": [message.model_dump() for message in request.messages],
            "thinking": {"type": "adaptive"},
        }
        if request.system:
            parameters["system"] = request.system
        if output_config:
            parameters["output_config"] = output_config

        # A stream that stalls mid-response raises the raw transport error, which the SDK's own retries don't cover
        for attempt in range(self.max_retries + 1):
            try:
                return self.stream_once(model_name, request, parameters)
            except self.transport_errors:
                if attempt == self.max_retries:
                    raise
                time.sleep(2 ** attempt)
        raise AssertionError("unreachable")

    def stream_once(self, model_name: str, request: LLMRequest, parameters: dict[str, Any]) -> ProviderResponse:
        # Streaming keeps long adversary calls clear of HTTP timeouts
        if self.refusal_fallback and model_name.startswith(FALLBACK_MODEL_PREFIXES):
            stream_context = self.client.beta.messages.stream(
                betas=["server-side-fallback-2026-07-01"],
                fallbacks="default",
                **parameters,
            )
        else:
            stream_context = self.client.messages.stream(**parameters)
        try:
            with stream_context as stream:
                message = stream.get_final_message()
        except TypeError as error:
            if "authentication" not in str(error):
                raise
            raise LLMError("No Anthropic credentials found. Add ANTHROPIC_API_KEY to .env (see .env.example)") from error

        if message.stop_reason == "refusal":
            stop_details = getattr(message, "stop_details", None)
            category = getattr(stop_details, "category", None) if stop_details else None
            raise LLMRefusal(
                f"{model_name} refused (category: {category}, request id: {message._request_id})",
                message.usage.input_tokens, message.usage.output_tokens,
            )
        if message.stop_reason == "max_tokens":
            raise LLMTruncated(
                f"{model_name} hit max_tokens={request.max_tokens}", message.usage.input_tokens, message.usage.output_tokens
            )

        text = "".join(block.text for block in message.content if block.type == "text")
        return ProviderResponse(
            text=text,
            served_model=message.model,
            input_tokens=message.usage.input_tokens,
            output_tokens=message.usage.output_tokens,
            stop_reason=message.stop_reason or "unknown",
        )


# Gemini has no max level, so max maps to its highest
GEMINI_THINKING_LEVELS = {"low": "LOW", "medium": "MEDIUM", "high": "HIGH", "xhigh": "XHIGH", "max": "XHIGH"}


class GeminiProvider:
    RETRYABLE_STATUS_CODES = {429, 500, 502, 503, 504}

    def __init__(self, max_retries: int):
        from google import genai
        from google.genai import errors, types

        if not (os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY")):
            raise LLMError("GEMINI_API_KEY is not set. Add it to .env (see .env.example)")
        # Without a timeout a stuck request waits forever. Free-tier batch calls with thinking can take several minutes
        self.client = genai.Client(http_options=types.HttpOptions(timeout=600_000))
        self.types = types
        self.errors = errors
        self.transport_errors = transport_error_types()
        self.max_retries = max_retries

    def list_models(self) -> list[str]:
        return sorted(model.name for model in self.client.models.list())

    def complete(self, model_name: str, request: LLMRequest) -> ProviderResponse:
        types = self.types
        contents = [
            types.Content(
                role="model" if message.role == "assistant" else "user",
                parts=[types.Part(text=message.content)],
            )
            for message in request.messages
        ]
        generation_config = types.GenerateContentConfig(
            system_instruction=request.system,
            temperature=request.temperature,
            max_output_tokens=request.max_tokens,
            response_mime_type="application/json" if request.schema_ else None,
            response_json_schema=request.schema_,
            # Thinking was most of each generator call's output and cost, so effort caps it
            thinking_config=types.ThinkingConfig(thinking_level=GEMINI_THINKING_LEVELS[request.effort]) if request.effort else None,
        )

        for attempt in range(self.max_retries + 1):
            try:
                response = self.client.models.generate_content(
                    model=model_name, contents=contents, config=generation_config
                )
                break
            except self.errors.APIError as error:
                # A daily free-tier quota won't reset for hours, so retrying is pointless
                if error.code == 429 and "PerDay" in str(error):
                    raise LLMError(f"{model_name} is out of its daily free-tier quota") from error
                if error.code not in self.RETRYABLE_STATUS_CODES or attempt == self.max_retries:
                    raise LLMError(f"{model_name} failed with {error.code}: {error.message}") from error
                time.sleep(2**attempt)
            except self.transport_errors as error:
                if attempt == self.max_retries:
                    raise LLMError(f"{model_name} failed after {attempt + 1} tries: {type(error).__name__}") from error
                time.sleep(2**attempt)

        candidate = response.candidates[0] if response.candidates else None
        finish_reason = candidate.finish_reason.name if candidate and candidate.finish_reason else "UNKNOWN"
        if finish_reason == "MAX_TOKENS":
            raise LLMTruncated(f"{model_name} hit max_tokens={request.max_tokens}")
        if finish_reason in ("SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "RECITATION"):
            raise LLMRefusal(f"{model_name} blocked the response ({finish_reason})")

        usage = response.usage_metadata
        output_tokens = (usage.candidates_token_count or 0) + (usage.thoughts_token_count or 0) if usage else 0
        return ProviderResponse(
            text=response.text or "",
            served_model=model_name,
            input_tokens=(usage.prompt_token_count or 0) if usage else 0,
            output_tokens=output_tokens,
            stop_reason=finish_reason,
        )


class OllamaProvider:
    def __init__(self, max_retries: int):
        host = os.environ.get("OLLAMA_HOST", "http://localhost:11434")
        if not host.startswith("http"):
            host = f"http://{host}"
        self.host = host.rstrip("/")
        self.max_retries = max_retries

    def list_models(self) -> list[str]:
        try:
            response = httpx.get(f"{self.host}/api/tags", timeout=10)
        except httpx.ConnectError as error:
            raise LLMError(f"Can't reach Ollama at {self.host}. Is the Ollama app running?") from error
        response.raise_for_status()
        return sorted(model["name"] for model in response.json()["models"])

    def complete(self, model_name: str, request: LLMRequest) -> ProviderResponse:
        messages = [message.model_dump() for message in request.messages]
        if request.system:
            messages.insert(0, {"role": "system", "content": request.system})
        options: dict[str, Any] = {"num_predict": request.max_tokens}
        if request.temperature is not None:
            options["temperature"] = request.temperature
        body: dict[str, Any] = {"model": model_name, "messages": messages, "stream": False, "options": options}
        if request.schema_:
            body["format"] = request.schema_
        if request.think is not None:
            body["think"] = request.think

        for attempt in range(self.max_retries + 1):
            try:
                response = httpx.post(f"{self.host}/api/chat", json=body, timeout=600)
                response.raise_for_status()
                break
            except httpx.ConnectError as error:
                raise LLMError(f"Can't reach Ollama at {self.host}. Is the Ollama app running?") from error
            except httpx.HTTPError:
                if attempt == self.max_retries:
                    raise
                time.sleep(2**attempt)

        payload = response.json()
        stop_reason = payload.get("done_reason", "stop")
        if stop_reason == "length":
            raise LLMTruncated(f"{model_name} hit max_tokens={request.max_tokens}")
        return ProviderResponse(
            text=payload["message"]["content"],
            served_model=model_name,
            input_tokens=payload.get("prompt_eval_count", 0),
            output_tokens=payload.get("eval_count", 0),
            stop_reason=stop_reason,
        )


class ResponseCache:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.lock = threading.Lock()
        self.connection = sqlite3.connect(path, check_same_thread=False)
        self.connection.execute(
            "CREATE TABLE IF NOT EXISTS responses (key TEXT PRIMARY KEY, result TEXT NOT NULL, created_at TEXT NOT NULL)"
        )
        self.connection.commit()

    def get(self, key: str) -> LLMResult | None:
        with self.lock:
            row = self.connection.execute("SELECT result FROM responses WHERE key = ?", (key,)).fetchone()
        if row is None:
            return None
        return LLMResult.model_validate_json(row[0])

    def put(self, key: str, result: LLMResult) -> None:
        with self.lock:
            self.connection.execute(
                "INSERT OR REPLACE INTO responses VALUES (?, ?, ?)",
                (key, result.model_dump_json(), datetime.now(timezone.utc).isoformat()),
            )
            self.connection.commit()


class UsageLog:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.path = path
        self.lock = threading.Lock()
        self.spent_by_provider: dict[str, float] = {}
        if path.exists():
            for line in path.read_text().splitlines():
                entry = json.loads(line)
                if not entry["cached"] and entry["cost_usd"]:
                    self.add_spend(entry["model"], entry["cost_usd"])

    def add_spend(self, model: str, cost: float) -> None:
        provider_name = split_model_spec(model)[0]
        self.spent_by_provider[provider_name] = self.spent_by_provider.get(provider_name, 0.0) + cost

    @property
    def total_spent(self) -> float:
        return sum(self.spent_by_provider.values())

    def record(self, result: LLMResult, tag: str | None) -> None:
        entry = {
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "tag": tag,
            "model": result.model,
            "served_model": result.served_model,
            "input_tokens": result.input_tokens,
            "output_tokens": result.output_tokens,
            "cost_usd": 0.0 if result.cached else result.cost_usd,
            "cached": result.cached,
        }
        with self.lock, open(self.path, "a") as file:
            file.write(json.dumps(entry) + "\n")
            if entry["cost_usd"]:
                self.add_spend(entry["model"], entry["cost_usd"])


class LLMClient:
    def __init__(self, configuration: Configuration, providers: dict[str, Provider] | None = None):
        self.configuration = configuration
        self.cache = ResponseCache(configuration.resolve(configuration.llm.cache_path))
        self.usage = UsageLog(configuration.resolve(configuration.llm.usage_path))
        self.providers: dict[str, Provider] = dict(providers or {})
        self.provider_lock = threading.Lock()

    def provider(self, name: str) -> Provider:
        with self.provider_lock:
            if name not in self.providers:
                settings = self.configuration.llm
                if name == "anthropic":
                    self.providers[name] = AnthropicProvider(settings.max_retries, settings.refusal_fallback)
                elif name == "gemini":
                    self.providers[name] = GeminiProvider(settings.max_retries)
                elif name == "ollama":
                    self.providers[name] = OllamaProvider(settings.max_retries)
                else:
                    raise ValueError(f"Unknown provider '{name}'")
            return self.providers[name]

    def complete(self, request: LLMRequest, tag: str | None = None, use_cache: bool = True) -> LLMResult:
        key = request.cache_key()
        if use_cache:
            cached = self.cache.get(key)
            if cached is not None:
                cached.cached = True
                self.usage.record(cached, tag)
                return cached

        provider_name, model_name = split_model_spec(request.model)
        # Checked before each paid call, so the overshoot is at most one call
        # Gemini runs on Google credits, so it has its own budget apart from the Anthropic one
        if provider_name == "gemini":
            budget, spent, setting = self.configuration.llm.gemini_budget_usd, self.usage.spent_by_provider.get("gemini", 0.0), "gemini_budget_usd"
        else:
            budget, spent, setting = self.configuration.llm.budget_usd, self.usage.spent_by_provider.get("anthropic", 0.0), "budget_usd"
        if provider_name != "ollama" and budget is not None and spent >= budget:
            raise BudgetExceeded(f"Spent ${spent:.2f} of the ${budget:.2f} {provider_name} budget. Raise llm.{setting} to continue")
        try:
            response = self.provider(provider_name).complete(model_name, request)
        except PaidFailure as error:
            if error.input_tokens or error.output_tokens:
                self.usage.record(LLMResult(
                    text="",
                    model=request.model,
                    served_model=request.model,
                    input_tokens=error.input_tokens,
                    output_tokens=error.output_tokens,
                    cost_usd=estimate_cost(provider_name, model_name, error.input_tokens, error.output_tokens),
                    stop_reason=type(error).__name__,
                ), tag)
            raise

        # Malformed JSON never reaches the cache, so a retry gets a fresh call
        if request.schema_:
            try:
                json.loads(response.text)
            except json.JSONDecodeError as error:
                raise LLMError(f"{request.model} returned invalid JSON: {response.text[:200]}") from error

        result = LLMResult(
            text=response.text,
            model=request.model,
            served_model=f"{provider_name}:{response.served_model}",
            input_tokens=response.input_tokens,
            output_tokens=response.output_tokens,
            cost_usd=estimate_cost(provider_name, model_name, response.input_tokens, response.output_tokens),
            stop_reason=response.stop_reason,
        )
        if use_cache:
            self.cache.put(key, result)
        self.usage.record(result, tag)
        return result

    def build_request(
        self,
        role: str,
        prompt: str | list[Message],
        system: str | None = None,
        schema: type[BaseModel] | None = None,
        sample_index: int = 0,
    ) -> LLMRequest:
        settings: RoleSettings = self.configuration.role(role)
        messages = [Message(role="user", content=prompt)] if isinstance(prompt, str) else prompt
        return LLMRequest(
            model=settings.model,
            messages=messages,
            system=system,
            max_tokens=settings.max_tokens,
            effort=settings.effort,
            temperature=settings.temperature,
            think=settings.think,
            schema_=schema.model_json_schema() if schema else None,
            sample_index=sample_index,
        )

    def ask(self, role: str, prompt: str | list[Message], system: str | None = None, tag: str | None = None) -> LLMResult:
        return self.complete(self.build_request(role, prompt, system), tag=tag)

    def ask_structured(
        self,
        role: str,
        prompt: str | list[Message],
        schema: type[ModelT],
        system: str | None = None,
        tag: str | None = None,
        sample_index: int = 0,
    ) -> tuple[ModelT, LLMResult]:
        request = self.build_request(role, prompt, system, schema, sample_index)
        try:
            result = self.complete(request, tag=tag)
            return schema.model_validate_json(result.text), result
        except (ValidationError, LLMError) as error:
            if isinstance(error, (LLMRefusal, LLMTruncated, BudgetExceeded)):
                raise
            # One retry under a different cache key
            retry_request = request.model_copy(update={"sample_index": request.sample_index + 10_000})
            result = self.complete(retry_request, tag=tag)
            return schema.model_validate_json(result.text), result

    def complete_many(self, requests: list[LLMRequest], tag: str | None = None) -> list[LLMResult]:
        with ThreadPoolExecutor(max_workers=self.configuration.llm.max_concurrency) as executor:
            return list(executor.map(lambda request: self.complete(request, tag=tag), requests))
