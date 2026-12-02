"""CLI entrypoint for running the Factorio AI Companion bridge."""

from __future__ import annotations

import logging
import signal
import sys
import threading

from bridge.agent import BridgeAgent
from bridge.config import BridgeConfig
from bridge.mock_llm import MockLLMClient
from bridge.ollama import ChatBackend, OllamaClient
from bridge.openai_compat import OpenAICompatClient
from bridge.rcon import RconAuthError, RconClient, RconError


logger = logging.getLogger("bridge.main")


def build_chat_backend(config: BridgeConfig, *, planner: bool = False) -> ChatBackend | None:
    """Construct primary or optional hybrid planner ChatBackend from BridgeConfig."""
    if config.mock_llm:
        return None if planner else MockLLMClient()

    if planner:
        has_override = any(
            (
                config.planner_backend,
                config.planner_url,
                config.planner_model,
                config.planner_api_key,
                config.planner_reasoning_effort,
            )
        )
        if not has_override:
            return None
        backend_kind = (config.planner_backend or config.llm_backend or "ollama").strip().lower()
        model = config.planner_model or config.openai_model or config.ollama_model
        think = config.ollama_autonomous_think
        effort = config.planner_reasoning_effort or config.openai_reasoning_effort
        if backend_kind == "openai":
            return OpenAICompatClient(
                url=config.planner_url or config.openai_base_url,
                model=model,
                api_key=config.planner_api_key or config.openai_api_key,
                think=think,
                reasoning_effort=effort,
                timeout=config.ollama_timeout,
            )
        return OllamaClient(
            url=config.planner_url or config.ollama_url,
            model=model,
            think=think,
            num_ctx=config.ollama_num_ctx,
            keep_alive=config.ollama_keep_alive,
            timeout=config.ollama_timeout,
        )

    backend_kind = (config.llm_backend or "ollama").strip().lower()
    if backend_kind == "openai":
        return OpenAICompatClient(
            url=config.openai_base_url,
            model=config.openai_model or config.ollama_model,
            api_key=config.openai_api_key,
            think=config.effective_chat_think,
            reasoning_effort=config.openai_reasoning_effort,
            timeout=config.ollama_timeout,
        )
    return OllamaClient(
        url=config.ollama_url,
        model=config.ollama_model,
        think=config.effective_chat_think,
        num_ctx=config.ollama_num_ctx,
        keep_alive=config.ollama_keep_alive,
        timeout=config.ollama_timeout,
    )


def main(argv: list[str] | None = None) -> int:
    """Start the bridge event loop with configured RCON and Ollama/OpenAI/mock backends."""
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )
    config = BridgeConfig.from_env_and_args(argv)

    llm = build_chat_backend(config, planner=False)
    assert llm is not None
    planner_llm = build_chat_backend(config, planner=True)

    stop_event = threading.Event()

    def _handle_sig(_signum: int, _frame: object) -> None:
        stop_event.set()

    signal.signal(signal.SIGINT, _handle_sig)
    signal.signal(signal.SIGTERM, _handle_sig)

    rcon = RconClient(
        host=config.rcon_host,
        port=config.rcon_port,
        password=config.rcon_password,
        timeout=5.0,
        auto_reconnect=True,
    )

    attempt = 0
    while not stop_event.is_set():
        try:
            rcon.connect()
            break
        except RconAuthError as exc:
            logger.error("RCON authentication failed at %s:%d: %s", config.rcon_host, config.rcon_port, exc)
            return 1
        except (OSError, RconError) as exc:
            if attempt % 8 == 0:
                logger.warning(
                    "Waiting for Factorio RCON at %s:%d (%s). Factorio only opens RCON in "
                    "--start-server mode (e.g. `python3 scripts/start_local_server.py`). Retrying every 2s...",
                    config.rcon_host,
                    config.rcon_port,
                    exc,
                )
            attempt += 1
            stop_event.wait(2.0)

    if stop_event.is_set():
        rcon.close()
        return 0

    logger.info(
        "Connected to Factorio RCON at %s:%d (backend=%s, model=%s, planner=%s, mock=%s, dynamic_tools=%s, chat_think=%s, auto_think=%s, fast_path=%s, workers=%d)",
        config.rcon_host,
        config.rcon_port,
        config.llm_backend,
        config.openai_model or config.ollama_model if config.llm_backend == "openai" else config.ollama_model,
        config.planner_model or ("same" if planner_llm is None else config.llm_backend),
        config.mock_llm,
        config.dynamic_tools_enabled,
        config.effective_chat_think,
        config.ollama_autonomous_think,
        config.fast_path_enabled,
        config.max_workers,
    )

    agent = BridgeAgent(config=config, rcon=rcon, llm=llm, planner_llm=planner_llm)
    try:
        agent.run(max_cycles=config.max_cycles, stop_event=stop_event)
    finally:
        agent.close()
        rcon.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
