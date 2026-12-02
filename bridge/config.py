"""Pure-stdlib configuration loader merging defaults, .env, env vars, and CLI args."""

from __future__ import annotations

import argparse
import os
from dataclasses import dataclass, field
from pathlib import Path


def parse_bool(val: str | bool) -> bool:
    """Parse common boolean strings ('true'/'false', '1'/'0', 'yes'/'no')."""
    if isinstance(val, bool):
        return val
    norm = str(val).strip().lower()
    if norm in ("1", "true", "yes", "on"):
        return True
    if norm in ("0", "false", "no", "off"):
        return False
    raise ValueError(f"Invalid boolean value: {val!r}")


def load_dotenv(env_path: Path) -> dict[str, str]:
    """Read key=value pairs from a .env file without external dependencies."""
    values: dict[str, str] = {}
    if not env_path.is_file():
        return values

    for raw_line in env_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].strip()
        if "=" not in line:
            continue
        key, raw_val = line.split("=", 1)
        key = key.strip()
        val = raw_val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
            val = val[1:-1]
        if key:
            values[key] = val
    return values


def _clamp_num_ctx(val: int) -> int:
    if val < 1024:
        return 1024
    if val > 16384:
        return 16384
    return val


def _clamp_num_predict(val: int) -> int:
    if val <= 0:
        return 0
    if val < 256:
        return 256
    if val > 8192:
        return 8192
    return val


def _clamp_workers(val: int) -> int:
    if val < 1:
        return 1
    if val > 16:
        return 16
    return val


@dataclass
class BridgeConfig:
    """Runtime settings for the Factorio AI Companion Python bridge."""

    rcon_host: str = "127.0.0.1"
    rcon_port: int = 27015
    rcon_password: str = "testpass"

    ollama_url: str = "http://localhost:11434/api/chat"
    ollama_model: str = "gemma4:12b"
    ollama_think: bool = False
    ollama_chat_think: bool | None = None
    ollama_autonomous_think: bool = True
    ollama_autonomous_num_predict: int = 1536
    ollama_num_ctx: int = 8192
    ollama_keep_alive: str = "30m"
    ollama_timeout: float = 60.0

    llm_backend: str = "ollama"
    openai_base_url: str = "https://api.openai.com/v1/chat/completions"
    openai_api_key: str = ""
    openai_model: str = ""
    openai_reasoning_effort: str = ""

    planner_backend: str = ""
    planner_url: str = ""
    planner_model: str = ""
    planner_api_key: str = ""
    planner_reasoning_effort: str = ""

    poll_interval: float = 0.5
    autonomous_interval: float = 20.0
    event_replan_cooldown: float = 2.0
    callout_cooldown: float = 120.0
    fast_path_enabled: bool = True
    dynamic_tools_enabled: bool = True
    max_workers: int = 4
    max_history_messages: int = 24

    @property
    def effective_chat_think(self) -> bool:
        """Return effective think flag for player chat turns."""
        if self.ollama_chat_think is not None:
            return bool(self.ollama_chat_think)
        return bool(self.ollama_think)

    mock_llm: bool = False
    max_cycles: int | None = None
    spawn_bots: list[str] = field(default_factory=list)

    @classmethod
    def from_env_and_args(
        cls,
        argv: list[str] | None = None,
        env_file: Path | None = None,
    ) -> BridgeConfig:
        """Build BridgeConfig with precedence: CLI flags > os.environ > .env > defaults."""
        parser = argparse.ArgumentParser(
            prog="bridge",
            description="Factorio 2.1 AI Companion external RCON + Ollama bridge",
        )
        parser.add_argument("--env-file", default=None, help="Path to .env file")
        parser.add_argument("--host", default=None, help="Factorio RCON host")
        parser.add_argument("--port", type=int, default=None, help="Factorio RCON port")
        parser.add_argument("--password", default=None, help="Factorio RCON password")
        parser.add_argument("--ollama-url", default=None, help="Ollama /api/chat endpoint URL")
        parser.add_argument("--model", default=None, help="Primary LLM model name")
        parser.add_argument(
            "--backend",
            choices=("ollama", "openai"),
            default=None,
            help="Primary LLM backend ('ollama' or OpenAI-compatible 'openai', default: ollama)",
        )
        parser.add_argument("--openai-url", default=None, help="OpenAI-compatible /chat/completions URL")
        parser.add_argument("--planner-model", default=None, help="Optional separate heavy model for [AUTONOMOUS]/[EVENT] turns")
        parser.add_argument(
            "--dynamic-tools",
            action=argparse.BooleanOptionalAction,
            default=None,
            help="Enable additive per-role/intent tool filtering (default: true)",
        )
        parser.add_argument(
            "--think",
            action=argparse.BooleanOptionalAction,
            default=None,
            help="Enable or disable Ollama thinking mode (default: false)",
        )
        parser.add_argument(
            "--chat-think",
            action=argparse.BooleanOptionalAction,
            default=None,
            help="Override thinking mode specifically for player chat replies",
        )
        parser.add_argument(
            "--autonomous-think",
            action=argparse.BooleanOptionalAction,
            default=None,
            help="Enable or disable thinking mode during autonomous/event turns (default: true)",
        )
        parser.add_argument(
            "--autonomous-num-predict",
            type=int,
            default=None,
            help="Optional token limit for autonomous/event turns (default: 1536; 0 disables)",
        )
        parser.add_argument("--num-ctx", type=int, default=None, help="Ollama num_ctx (1024..16384)")
        parser.add_argument("--keep-alive", default=None, help="Ollama keep_alive duration (e.g. 30m)")
        parser.add_argument("--ollama-timeout", type=float, default=None, help="Ollama HTTP timeout in seconds")
        parser.add_argument("--poll-interval", type=float, default=None, help="Loop poll interval in seconds")
        parser.add_argument(
            "--autonomous-interval",
            type=float,
            default=None,
            help="Seconds between autonomous planning decisions per idle bot",
        )
        parser.add_argument(
            "--event-replan-cooldown",
            type=float,
            default=None,
            help="Minimum seconds between event-triggered replans per bot (default: 2.0)",
        )
        parser.add_argument(
            "--callout-cooldown",
            type=float,
            default=None,
            help="Minimum seconds between situational alerts per bot (default: 120.0)",
        )
        parser.add_argument(
            "--fast-path",
            action=argparse.BooleanOptionalAction,
            default=None,
            help="Enable or disable rule-based fast-path for urgent chat orders (default: true)",
        )
        parser.add_argument(
            "--max-workers",
            type=int,
            default=None,
            help="Max parallel worker threads for per-bot LLM turns (1..16, default: 4)",
        )
        parser.add_argument("--max-history", type=int, default=None, help="Max non-system history messages per bot")
        parser.add_argument("--mock-llm", action="store_true", help="Use deterministic offline mock LLM")
        parser.add_argument("--max-cycles", type=int, default=None, help="Stop after N event loop cycles")
        parser.add_argument(
            "--spawn",
            action="append",
            default=[],
            help="Spawn bot on startup as Name or Name:role (repeatable)",
        )

        args = parser.parse_args(argv)

        resolved_env_path = (
            Path(args.env_file)
            if args.env_file
            else (env_file if env_file is not None else Path.cwd() / ".env")
        )
        dotenv = load_dotenv(resolved_env_path)

        def get_val(env_key: str, default: str) -> str:
            if env_key in os.environ and os.environ[env_key] != "":
                return os.environ[env_key]
            if env_key in dotenv and dotenv[env_key] != "":
                return dotenv[env_key]
            return default

        defaults = cls()
        num_ctx_raw = (
            args.num_ctx
            if args.num_ctx is not None
            else int(get_val("OLLAMA_NUM_CTX", str(defaults.ollama_num_ctx)))
        )

        env_spawns = [
            item.strip()
            for item in get_val("BOT_SPAWNS", "").split(",")
            if item.strip()
        ]

        return cls(
            rcon_host=args.host if args.host is not None else get_val("RCON_HOST", defaults.rcon_host),
            rcon_port=args.port if args.port is not None else int(get_val("RCON_PORT", str(defaults.rcon_port))),
            rcon_password=(
                args.password if args.password is not None else get_val("RCON_PASSWORD", defaults.rcon_password)
            ),
            ollama_url=(
                args.ollama_url if args.ollama_url is not None else get_val("OLLAMA_URL", defaults.ollama_url)
            ),
            ollama_model=args.model if args.model is not None else get_val("OLLAMA_MODEL", defaults.ollama_model),
            ollama_think=(
                args.think
                if args.think is not None
                else parse_bool(get_val("OLLAMA_THINK", str(defaults.ollama_think)))
            ),
            ollama_chat_think=(
                args.chat_think
                if args.chat_think is not None
                else (
                    parse_bool(get_val("OLLAMA_CHAT_THINK", ""))
                    if get_val("OLLAMA_CHAT_THINK", "") != ""
                    else None
                )
            ),
            ollama_autonomous_think=(
                args.autonomous_think
                if args.autonomous_think is not None
                else parse_bool(get_val("OLLAMA_AUTONOMOUS_THINK", str(defaults.ollama_autonomous_think)))
            ),
            ollama_autonomous_num_predict=_clamp_num_predict(
                args.autonomous_num_predict
                if args.autonomous_num_predict is not None
                else int(get_val("OLLAMA_AUTONOMOUS_NUM_PREDICT", str(defaults.ollama_autonomous_num_predict)))
            ),
            ollama_num_ctx=_clamp_num_ctx(int(num_ctx_raw)),
            ollama_keep_alive=(
                args.keep_alive if args.keep_alive is not None else get_val("OLLAMA_KEEP_ALIVE", defaults.ollama_keep_alive)
            ),
            ollama_timeout=(
                args.ollama_timeout
                if args.ollama_timeout is not None
                else float(get_val("OLLAMA_TIMEOUT", str(defaults.ollama_timeout)))
            ),
            llm_backend=(
                args.backend
                if args.backend is not None
                else get_val("LLM_BACKEND", defaults.llm_backend).strip().lower()
            ),
            openai_base_url=(
                args.openai_url
                if args.openai_url is not None
                else (
                    get_val("OPENAI_BASE_URL", "")
                    or get_val("LLM_API_URL", defaults.openai_base_url)
                )
            ),
            openai_api_key=get_val("OPENAI_API_KEY", "") or get_val("LLM_API_KEY", defaults.openai_api_key),
            openai_model=get_val("OPENAI_MODEL", "") or get_val("LLM_MODEL", defaults.openai_model),
            openai_reasoning_effort=get_val("OPENAI_REASONING_EFFORT", defaults.openai_reasoning_effort),
            planner_backend=get_val("PLANNER_LLM_BACKEND", defaults.planner_backend).strip().lower(),
            planner_url=get_val("PLANNER_LLM_URL", defaults.planner_url),
            planner_model=(
                args.planner_model
                if args.planner_model is not None
                else get_val("PLANNER_LLM_MODEL", defaults.planner_model)
            ),
            planner_api_key=get_val("PLANNER_LLM_API_KEY", defaults.planner_api_key),
            planner_reasoning_effort=get_val("PLANNER_LLM_REASONING_EFFORT", defaults.planner_reasoning_effort),
            poll_interval=(
                args.poll_interval
                if args.poll_interval is not None
                else float(get_val("POLL_INTERVAL", str(defaults.poll_interval)))
            ),
            autonomous_interval=(
                args.autonomous_interval
                if args.autonomous_interval is not None
                else float(get_val("AUTONOMOUS_INTERVAL", str(defaults.autonomous_interval)))
            ),
            event_replan_cooldown=max(
                0.0,
                args.event_replan_cooldown
                if args.event_replan_cooldown is not None
                else float(get_val("EVENT_REPLAN_COOLDOWN", str(defaults.event_replan_cooldown))),
            ),
            callout_cooldown=max(
                0.0,
                args.callout_cooldown
                if args.callout_cooldown is not None
                else float(get_val("CALLOUT_COOLDOWN", str(defaults.callout_cooldown))),
            ),
            fast_path_enabled=(
                args.fast_path
                if args.fast_path is not None
                else parse_bool(get_val("FAST_PATH_ENABLED", str(defaults.fast_path_enabled)))
            ),
            dynamic_tools_enabled=(
                args.dynamic_tools
                if args.dynamic_tools is not None
                else parse_bool(get_val("DYNAMIC_TOOLS_ENABLED", str(defaults.dynamic_tools_enabled)))
            ),
            max_workers=_clamp_workers(
                args.max_workers
                if args.max_workers is not None
                else int(get_val("BRIDGE_MAX_WORKERS", str(defaults.max_workers)))
            ),
            max_history_messages=(
                args.max_history
                if args.max_history is not None
                else int(get_val("MAX_HISTORY_MESSAGES", str(defaults.max_history_messages)))
            ),
            mock_llm=bool(args.mock_llm),
            max_cycles=args.max_cycles,
            spawn_bots=list(args.spawn) if args.spawn else env_spawns,
        )
