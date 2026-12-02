"""Pure-stdlib OpenAI-compatible Chat Completions backend implementing ChatBackend."""

from __future__ import annotations

import json
import logging
import urllib.error
import urllib.request
from typing import Any

from bridge.ollama import ChatResponse, OllamaError, ToolCall


logger = logging.getLogger("bridge.openai_compat")


def normalize_chat_completions_url(url: str) -> str:
    """Ensure base URL points to a /chat/completions endpoint without clobbering explicit full paths."""
    clean = str(url or "").strip().rstrip("/")
    if not clean:
        return "https://api.openai.com/v1/chat/completions"
    if clean.endswith("/chat/completions"):
        return clean
    if clean.endswith("/v1") or clean.endswith("/openai"):
        return f"{clean}/chat/completions"
    return f"{clean}/chat/completions"


class OpenAICompatClient:
    """Direct HTTP client for OpenAI-compatible /chat/completions APIs (OpenAI, Gemini, OpenRouter, LM Studio, vLLM)."""

    def __init__(
        self,
        url: str = "https://api.openai.com/v1/chat/completions",
        model: str = "gpt-4o-mini",
        api_key: str = "",
        think: bool = False,
        reasoning_effort: str = "",
        timeout: float = 60.0,
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        self.url = normalize_chat_completions_url(url)
        self.model = str(model or "").strip() or "gpt-4o-mini"
        self.api_key = str(api_key or "").strip()
        self.think = bool(think)
        self.reasoning_effort = str(reasoning_effort or "").strip()
        self.timeout = float(timeout)
        self.extra_headers = dict(extra_headers or {})

    @staticmethod
    def _convert_messages(messages: list[dict[str, Any]]) -> list[dict[str, Any]]:
        """Translate internal Ollama-format messages into OpenAI Chat Completions schema."""
        converted: list[dict[str, Any]] = []
        pending_tool_ids: list[str] = []
        call_counter = 0

        for msg in messages:
            if not isinstance(msg, dict):
                continue
            role = str(msg.get("role") or "user")

            if role == "assistant" and isinstance(msg.get("tool_calls"), list) and msg["tool_calls"]:
                oa_calls: list[dict[str, Any]] = []
                pending_tool_ids = []
                for tc in msg["tool_calls"]:
                    if not isinstance(tc, dict):
                        continue
                    fn = tc.get("function") or {}
                    if not isinstance(fn, dict):
                        continue
                    name = str(fn.get("name") or "").strip()
                    if not name:
                        continue
                    call_counter += 1
                    cid = str(tc.get("id") or f"call_{call_counter}")
                    raw_args = fn.get("arguments")
                    if isinstance(raw_args, str):
                        args_str = raw_args
                    else:
                        args_str = json.dumps(raw_args if raw_args is not None else {}, ensure_ascii=False, sort_keys=True)
                    oa_calls.append(
                        {
                            "id": cid,
                            "type": "function",
                            "function": {
                                "name": name,
                                "arguments": args_str,
                            },
                        }
                    )
                    pending_tool_ids.append(cid)

                out_msg: dict[str, Any] = {
                    "role": "assistant",
                    "content": msg.get("content") or None,
                }
                if oa_calls:
                    out_msg["tool_calls"] = oa_calls
                converted.append(out_msg)
                continue

            if role == "tool":
                cid = str(msg.get("tool_call_id") or "")
                if not cid and pending_tool_ids:
                    cid = pending_tool_ids.pop(0)
                elif not cid:
                    call_counter += 1
                    cid = f"call_{call_counter}"
                tool_entry: dict[str, Any] = {
                    "role": "tool",
                    "tool_call_id": cid,
                    "content": str(msg.get("content") or ""),
                }
                if msg.get("name"):
                    tool_entry["name"] = str(msg["name"])
                converted.append(tool_entry)
                continue

            pending_tool_ids = []
            converted.append(
                {
                    "role": role,
                    "content": str(msg.get("content") or ""),
                }
            )

        return converted

    def build_payload(
        self,
        messages: list[dict[str, Any]],
        tools: list[dict[str, Any]],
        *,
        think: bool | None = None,
        num_predict: int | None = None,
        include_reasoning: bool = True,
    ) -> dict[str, Any]:
        """Construct an OpenAI-compatible /chat/completions JSON payload."""
        effective_think = self.think if think is None else bool(think)
        payload: dict[str, Any] = {
            "model": self.model,
            "messages": self._convert_messages(messages),
        }
        if tools:
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        if num_predict is not None and int(num_predict) > 0:
            payload["max_tokens"] = int(num_predict)
        if include_reasoning and effective_think and self.reasoning_effort:
            payload["reasoning_effort"] = self.reasoning_effort
        return payload

    @staticmethod
    def parse_response(data: dict[str, Any]) -> ChatResponse:
        """Parse an OpenAI-compatible Chat Completions JSON response into ChatResponse."""
        if not isinstance(data, dict):
            raise OllamaError(f"Expected JSON object from API, got {type(data).__name__}")
        if "error" in data and data["error"]:
            raise OllamaError(f"API returned error: {data['error']}")

        choices = data.get("choices") or []
        if not isinstance(choices, list) or not choices:
            raise OllamaError(f"Missing 'choices' in API response: {data!r}")

        first = choices[0] or {}
        msg = first.get("message") or {}
        if not isinstance(msg, dict):
            raise OllamaError(f"Malformed API 'message' field: {msg!r}")

        content = str(msg.get("content") or "").strip()
        thinking = str(msg.get("reasoning_content") or msg.get("reasoning") or "").strip()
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
        headers: dict[str, str] = {"Content-Type": "application/json"}
        if self.api_key:
            headers["Authorization"] = f"Bearer {self.api_key}"
        for hk, hv in self.extra_headers.items():
            headers[hk] = hv

        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            self.url,
            data=body,
            headers=headers,
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            raw_text = resp.read().decode("utf-8", errors="replace")

        try:
            data = json.loads(raw_text)
        except json.JSONDecodeError as exc:
            raise OllamaError(f"Invalid JSON from API: {raw_text[:300]!r}") from exc

        return self.parse_response(data)

    def chat(
        self,
        messages: list[dict[str, Any]],
        tools: list[dict[str, Any]],
        *,
        think: bool | None = None,
        num_predict: int | None = None,
    ) -> ChatResponse:
        """POST a chat completion request to an OpenAI-compatible API and return ChatResponse."""
        payload = self.build_payload(messages, tools, think=think, num_predict=num_predict, include_reasoning=True)
        try:
            return self._post_payload(payload)
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace") if exc.fp else ""
            if exc.code == 400 and "reasoning_effort" in payload and "reasoning" in err_body.lower():
                logger.warning(
                    "Model %s rejected reasoning_effort (%s); retrying once without reasoning_effort.",
                    self.model,
                    err_body or exc.reason,
                )
                fallback_payload = self.build_payload(
                    messages,
                    tools,
                    think=think,
                    num_predict=num_predict,
                    include_reasoning=False,
                )
                try:
                    return self._post_payload(fallback_payload)
                except urllib.error.HTTPError as exc2:
                    err_body2 = exc2.read().decode("utf-8", errors="replace") if exc2.fp else ""
                    raise OllamaError(f"API HTTP {exc2.code}: {err_body2 or exc2.reason}") from exc2
                except (urllib.error.URLError, TimeoutError, OSError) as exc2:
                    raise OllamaError(f"API connection failed ({self.url}): {exc2}") from exc2
            raise OllamaError(f"API HTTP {exc.code}: {err_body or exc.reason}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise OllamaError(f"API connection failed ({self.url}): {exc}") from exc
