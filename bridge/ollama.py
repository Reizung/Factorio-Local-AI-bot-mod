"""Native Ollama /api/chat client with tool-calling support (pure stdlib)."""

from __future__ import annotations

import json
import logging
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from typing import Any, Protocol


logger = logging.getLogger("bridge.ollama")


class OllamaError(RuntimeError):
    """Raised when communicating with or decoding responses from Ollama fails."""


@dataclass
class ToolCall:
    """Normalized function/tool call returned by a chat backend."""

    name: str
    arguments: dict[str, Any] = field(default_factory=dict)


@dataclass
class ChatResponse:
    """Normalized assistant turn returned by a chat backend."""

    content: str = ""
    tool_calls: list[ToolCall] = field(default_factory=list)
    thinking: str = ""
    raw: dict[str, Any] = field(default_factory=dict)


class ChatBackend(Protocol):
    """Minimal chat completion interface shared by OllamaClient and MockLLMClient."""

    def chat(
        self,
        messages: list[dict[str, Any]],
        tools: list[dict[str, Any]],
        *,
        think: bool | None = None,
        num_predict: int | None = None,
    ) -> ChatResponse:
        """Run one chat completion turn and return a ChatResponse."""


class OllamaClient:
    """Direct HTTP client for Ollama's native /api/chat endpoint."""

    def __init__(
        self,
        url: str = "http://localhost:11434/api/chat",
        model: str = "gemma4:12b",
        think: bool = False,
        num_ctx: int = 8192,
        keep_alive: str = "30m",
        timeout: float = 60.0,
    ) -> None:
        self.url = url
        self.model = model
        self.think = bool(think)
        self.num_ctx = int(num_ctx)
        self.keep_alive = keep_alive
        self.timeout = float(timeout)

    def build_payload(
        self,
        messages: list[dict[str, Any]],
        tools: list[dict[str, Any]],
        *,
        think: bool | None = None,
        num_predict: int | None = None,
    ) -> dict[str, Any]:
        """Construct the exact JSON payload expected by Ollama /api/chat."""
        effective_think = self.think if think is None else bool(think)
        options: dict[str, Any] = {"num_ctx": self.num_ctx}
        if num_predict is not None and int(num_predict) > 0:
            options["num_predict"] = int(num_predict)

        payload: dict[str, Any] = {
            "model": self.model,
            "messages": messages,
            "stream": False,
            "think": effective_think,
            "keep_alive": self.keep_alive,
            "options": options,
        }
        if tools:
            payload["tools"] = tools
        return payload

    @staticmethod
    def parse_response(data: dict[str, Any]) -> ChatResponse:
        """Parse Ollama /api/chat JSON response into ChatResponse."""
        if not isinstance(data, dict):
            raise OllamaError(f"Expected JSON object from Ollama, got {type(data).__name__}")
        if "error" in data and data["error"]:
            raise OllamaError(f"Ollama returned error: {data['error']}")

        msg = data.get("message") or {}
        if not isinstance(msg, dict):
            raise OllamaError(f"Malformed Ollama 'message' field: {msg!r}")

        content = str(msg.get("content") or "").strip()
        thinking = str(msg.get("thinking") or "").strip()
        parsed_calls: list[ToolCall] = []

        raw_calls = msg.get("tool_calls") or []
        if isinstance(raw_calls, list):
            for entry in raw_calls:
                if not isinstance(entry, dict):
                    continue
                fn = entry.get("function") or {}
                if not isinstance(fn, dict):
                    continue
                name = str(fn.get("name") or "").strip()
                if not name:
                    continue
                raw_args = fn.get("arguments")
                if isinstance(raw_args, dict):
                    args = dict(raw_args)
                elif isinstance(raw_args, str) and raw_args.strip():
                    try:
                        decoded_args = json.loads(raw_args)
                        args = decoded_args if isinstance(decoded_args, dict) else {}
                    except json.JSONDecodeError:
                        args = {}
                else:
                    args = {}
                parsed_calls.append(ToolCall(name=name, arguments=args))

        return ChatResponse(content=content, tool_calls=parsed_calls, thinking=thinking, raw=data)

    def _post_payload(self, payload: dict[str, Any]) -> ChatResponse:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            self.url,
            data=body,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            raw_text = resp.read().decode("utf-8", errors="replace")

        try:
            data = json.loads(raw_text)
        except json.JSONDecodeError as exc:
            raise OllamaError(f"Invalid JSON from Ollama: {raw_text[:300]!r}") from exc

        return self.parse_response(data)

    def chat(
        self,
        messages: list[dict[str, Any]],
        tools: list[dict[str, Any]],
        *,
        think: bool | None = None,
        num_predict: int | None = None,
    ) -> ChatResponse:
        """POST a chat completion request to Ollama and return parsed ChatResponse."""
        effective_think = self.think if think is None else bool(think)
        payload = self.build_payload(messages, tools, think=effective_think, num_predict=num_predict)
        try:
            return self._post_payload(payload)
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace") if exc.fp else ""
            if exc.code == 400 and effective_think and "think" in err_body.lower():
                logger.warning(
                    "Model %s rejected think=true (%s); retrying once with think=false.",
                    self.model,
                    err_body or exc.reason,
                )
                fallback_payload = self.build_payload(messages, tools, think=False, num_predict=num_predict)
                try:
                    return self._post_payload(fallback_payload)
                except urllib.error.HTTPError as exc2:
                    err_body2 = exc2.read().decode("utf-8", errors="replace") if exc2.fp else ""
                    raise OllamaError(f"Ollama HTTP {exc2.code}: {err_body2 or exc2.reason}") from exc2
                except (urllib.error.URLError, TimeoutError, OSError) as exc2:
                    raise OllamaError(f"Ollama connection failed ({self.url}): {exc2}") from exc2
            raise OllamaError(f"Ollama HTTP {exc.code}: {err_body or exc.reason}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise OllamaError(f"Ollama connection failed ({self.url}): {exc}") from exc
