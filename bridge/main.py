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
from bridge.rcon import RconAuthError, RconClient, RconError


logger = logging.getLogger("bridge.main")


def main(argv: list[str] | None = None) -> int:
    """Start the bridge event loop with configured RCON and Ollama/mock backends."""
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )
    config = BridgeConfig.from_env_and_args(argv)

    llm: ChatBackend
    if config.mock_llm:
        llm = MockLLMClient()
    else:
        llm = OllamaClient(
            url=config.ollama_url,
            model=config.ollama_model,
            think=config.effective_chat_think,
            num_ctx=config.ollama_num_ctx,
            keep_alive=config.ollama_keep_alive,
            timeout=config.ollama_timeout,
        )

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
        "Connected to Factorio RCON at %s:%d (model=%s, mock=%s, chat_think=%s, auto_think=%s, auto_num_predict=%d)",
        config.rcon_host,
        config.rcon_port,
        config.ollama_model,
        config.mock_llm,
        config.effective_chat_think,
        config.ollama_autonomous_think,
        config.ollama_autonomous_num_predict,
    )

    try:
        agent = BridgeAgent(config=config, rcon=rcon, llm=llm)
        agent.run(max_cycles=config.max_cycles, stop_event=stop_event)
    finally:
        rcon.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
