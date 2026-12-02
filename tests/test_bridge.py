"""Unit tests for the Python AI Companion bridge modules (no Factorio or live Ollama needed)."""

from __future__ import annotations

import io
import json
import sys
from pathlib import Path
from typing import Any
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from bridge.agent import BridgeAgent, format_bot_state_compact
from bridge.config import BridgeConfig
from bridge.memory import BotMemory, build_system_prompt
from bridge.mock_llm import MockLLMClient
from bridge.ollama import OllamaClient, ToolCall
from bridge.tools import TOOL_DEFINITIONS


class _FakeHTTPResponse:
    def __init__(self, payload: dict[str, Any]) -> None:
        self._buf = io.BytesIO(json.dumps(payload).encode("utf-8"))

    def read(self) -> bytes:
        return self._buf.read()

    def __enter__(self) -> _FakeHTTPResponse:
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        return None


class _FakeRcon:
    """In-memory RCON stub implementing execute_json for BridgeAgent unit tests."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, dict[str, Any] | None]] = []
        self.bots: dict[str, dict[str, Any]] = {
            "ada": {
                "bot_id": "ada",
                "name": "Ada",
                "role": "engineer",
                "mode": "autonomous",
                "valid": True,
                "position": {"x": 0.0, "y": 0.0},
                "vehicle": None,
                "active_task": None,
                "task_queue_length": 0,
                "inventory": [{"name": "iron-plate", "count": 10}],
            },
            "bob": {
                "bot_id": "bob",
                "name": "Bob",
                "role": "miner",
                "mode": "manual",
                "valid": True,
                "position": {"x": 4.0, "y": 0.0},
                "vehicle": None,
                "active_task": None,
                "task_queue_length": 0,
                "inventory": {},
            },
            "cara": {
                "bot_id": "cara",
                "name": "Cara",
                "role": "builder",
                "mode": "stopped",
                "valid": True,
                "position": {"x": -4.0, "y": 0.0},
                "vehicle": None,
                "active_task": None,
                "task_queue_length": 0,
                "inventory": [],
            },
        }
        self.chat_messages: list[dict[str, Any]] = []
        self.said: list[tuple[str, str]] = []

    def execute_json(self, command: str, payload: dict[str, Any] | None = None) -> dict[str, Any]:
        self.calls.append((command, payload))
        p = payload or {}
        if command == "ai_list_bots":
            return {"ok": True, "bots": [self.bots[k] for k in sorted(self.bots)]}
        if command == "ai_poll_chat":
            since = int(p.get("since_id") or 0)
            msgs = [m for m in self.chat_messages if m["id"] > since]
            latest = max((m["id"] for m in self.chat_messages), default=0)
            return {"ok": True, "latest_id": latest, "messages": msgs or {}}
        if command == "ai_get_state":
            bid = p["bot_id"]
            st = dict(self.bots[bid])
            st["ok"] = True
            return st
        if command == "ai_say":
            self.said.append((p["bot_id"], p["message"]))
            return {"ok": True}
        if command == "ai_get_factory_summary":
            return {
                "ok": True,
                "power": {"production_kw": 900, "consumption_kw": 300, "satisfaction": 1.0},
                "production": [{"name": "iron-plate", "produced_per_min": 45, "consumed_per_min": 10}],
                "nearest_resources": {"iron-ore": {"distance": 12.5, "position": {"x": 12, "y": 3}}},
                "nearest_water": {"distance": 24.0, "position": {"x": 20, "y": -10}},
                "entity_counts": {"stone-furnace": 4},
            }
        if command.startswith("ai_"):
            return {"ok": True, "bot_id": p.get("bot_id"), "task_type": command[3:], "issued_by": p.get("issued_by")}
        return {"ok": False, "error": "unknown_command"}


def test_config_defaults_and_dotenv(tmp_path: Path, monkeypatch: Any) -> None:
    for var in (
        "RCON_HOST",
        "RCON_PORT",
        "RCON_PASSWORD",
        "OLLAMA_URL",
        "OLLAMA_MODEL",
        "OLLAMA_THINK",
        "OLLAMA_NUM_CTX",
        "OLLAMA_KEEP_ALIVE",
        "AUTONOMOUS_INTERVAL",
    ):
        monkeypatch.delenv(var, raising=False)

    cfg_default = BridgeConfig.from_env_and_args([], env_file=tmp_path / "missing.env")
    assert cfg_default.ollama_url == "http://localhost:11434/api/chat"
    assert cfg_default.ollama_model == "gemma4:12b"
    assert cfg_default.ollama_think is False
    assert cfg_default.ollama_num_ctx == 8192
    assert cfg_default.ollama_keep_alive == "30m"
    assert cfg_default.autonomous_interval == 20.0

    env_file = tmp_path / ".env"
    env_file.write_text(
        'OLLAMA_MODEL="qwen3.5:9b"\nOLLAMA_NUM_CTX=16384\nOLLAMA_THINK=true\n',
        encoding="utf-8",
    )
    cfg = BridgeConfig.from_env_and_args(["--num-ctx", "32768", "--no-think"], env_file=env_file)
    assert cfg.ollama_model == "qwen3.5:9b"
    assert cfg.ollama_num_ctx == 16384  # clamped to max 16384
    assert cfg.ollama_think is False  # CLI overrides .env


def test_ollama_payload_and_tool_call_parsing() -> None:
    client = OllamaClient()
    captured: dict[str, Any] = {}

    def fake_urlopen(req: Any, timeout: float = 60.0) -> _FakeHTTPResponse:
        captured["url"] = req.full_url
        captured["timeout"] = timeout
        captured["body"] = json.loads(req.data.decode("utf-8"))
        return _FakeHTTPResponse(
            {
                "message": {
                    "role": "assistant",
                    "content": "",
                    "tool_calls": [
                        {"function": {"name": "move_to", "arguments": {"x": 5, "y": -3}}},
                        {"function": {"name": "craft_item", "arguments": '{"recipe_name":"iron-gear-wheel","count":2}'}},
                    ],
                }
            }
        )

    with patch("urllib.request.urlopen", side_effect=fake_urlopen):
        resp = client.chat([{"role": "user", "content": "Hello"}], [{"type": "function", "function": {"name": "move_to"}}])

    assert captured["url"] == "http://localhost:11434/api/chat"
    assert captured["body"]["model"] == "gemma4:12b"
    assert captured["body"]["think"] is False
    assert captured["body"]["stream"] is False
    assert captured["body"]["keep_alive"] == "30m"
    assert captured["body"]["options"] == {"num_ctx": 8192}
    assert len(resp.tool_calls) == 2
    assert resp.tool_calls[0].name == "move_to"
    assert resp.tool_calls[0].arguments == {"x": 5, "y": -3}
    assert resp.tool_calls[1].name == "craft_item"
    assert resp.tool_calls[1].arguments == {"recipe_name": "iron-gear-wheel", "count": 2}


def test_bot_memory_isolation_and_turn_safe_trimming() -> None:
    mem = BotMemory("ada", "Ada", "builder", max_messages=5)
    # Turn 1 (4 messages: user -> assistant(tool_calls) -> tool -> assistant)
    mem.append({"role": "user", "content": "turn 1"})
    mem.append({"role": "assistant", "content": "", "tool_calls": [{"function": {"name": "stop", "arguments": {}}}]})
    mem.append({"role": "tool", "name": "stop", "content": '{"ok":true}'})
    mem.append({"role": "assistant", "content": "ok"})
    # Turn 2 (2 messages pushes total to 6 > 5, must drop ALL of turn 1!)
    mem.append({"role": "user", "content": "turn 2"})
    mem.append({"role": "assistant", "content": "done"})

    assert len(mem.history) == 2
    assert mem.history[0]["role"] == "user"
    assert mem.history[0]["content"] == "turn 2"
    full = mem.messages()
    assert full[0]["role"] == "system"
    assert "Ada" in full[0]["content"]


def test_bridge_agent_chat_priority_filtering_and_autonomous_gating() -> None:
    now = [100.0]
    rcon = _FakeRcon()
    llm = MockLLMClient()
    cfg = BridgeConfig(autonomous_interval=20.0, max_history_messages=24)
    agent = BridgeAgent(config=cfg, rcon=rcon, llm=llm, clock=lambda: now[0])

    # Cycle 1: unaddressed small talk + addressed "@Ada come here"
    rcon.chat_messages = [
        {
            "id": 1,
            "tick": 10,
            "player_index": 1,
            "player_name": "Alice",
            "position": {"x": 10, "y": -4},
            "message": "How are you all doing today?",
            "addressed_bots": {},  # Factorio empty table quirk!
        },
        {
            "id": 2,
            "tick": 11,
            "player_index": 1,
            "player_name": "Alice",
            "position": {"x": 10, "y": -4},
            "message": "@Ada come here",
            "addressed_bots": ["ada"],
        },
    ]

    res1 = agent.step()
    assert res1["chat_handled"] == 1
    assert res1["autonomous_runs"] == 0  # preempted by chat!
    assert agent.stats["chat_ignored"] == 1
    move_calls = [c for c in rcon.calls if c[0] == "ai_move_to"]
    assert len(move_calls) == 1
    assert move_calls[0][1] == {"bot_id": "ada", "x": 10.0, "y": -4.0, "issued_by": "Alice"}
    assert len(rcon.said) == 1 and rcon.said[0][0] == "ada"

    # Cycle 2: no chat -> only autonomous idle bot 'ada' runs (bob=manual, cara=stopped)
    res2 = agent.step()
    assert res2["chat_handled"] == 0
    assert res2["autonomous_runs"] == 1
    assert agent.stats["autonomous_runs"] == 1

    # Cycle 3: 5 seconds later (< 20s interval) -> autonomous cooldown blocks rerun
    now[0] += 5.0
    res3 = agent.step()
    assert res3["autonomous_runs"] == 0

    # Cycle 4: 21 seconds later -> autonomous runs again for ada only
    now[0] += 21.0
    res4 = agent.step()
    assert res4["autonomous_runs"] == 1


def test_engineer_prompt_tools_and_autonomous_factory_summary() -> None:
    prompt = build_system_prompt("Ada", "engineer")
    assert "Factorio 2.1 engineer" in prompt
    assert "build_module" in prompt
    assert "get_factory_summary" in prompt

    tool_names = {t["function"]["name"] for t in TOOL_DEFINITIONS}
    assert {"get_factory_summary", "build_module"}.issubset(tool_names)

    # Verify MockLLMClient parses Milestone 4 chat commands
    mock = MockLLMClient()
    r_sum = mock.chat([{"role": "user", "content": "Sender: Alice\nMessage: @Ada fabriksstatus"}], TOOL_DEFINITIONS)
    assert len(r_sum.tool_calls) == 1 and r_sum.tool_calls[0].name == "get_factory_summary"
    r_mod = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Ada bygg modul assembler_line 2 recipe=iron-gear-wheel"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_mod.tool_calls) == 1 and r_mod.tool_calls[0].name == "build_module"
    assert r_mod.tool_calls[0].arguments == {
        "module_type": "assembler_line",
        "count": 2,
        "recipe": "iron-gear-wheel",
    }

    # Verify autonomous planning fetches factory summary and executes returned build_module
    now = [100.0]
    rcon = _FakeRcon()
    seen_auto_prompts: list[str] = []

    def auto_cb(text: str) -> ToolCall:
        seen_auto_prompts.append(text)
        return ToolCall("build_module", {"module_type": "smelting_column", "count": 2})

    agent = BridgeAgent(
        config=BridgeConfig(autonomous_interval=20.0),
        rcon=rcon,
        llm=MockLLMClient(autonomous_action=auto_cb),
        clock=lambda: now[0],
    )
    res = agent.step()
    assert res["autonomous_runs"] == 1
    assert len(seen_auto_prompts) == 1
    assert "FactorySummary:" in seen_auto_prompts[0]
    assert "900/300kW" in seen_auto_prompts[0]
    build_calls = [c for c in rcon.calls if c[0] == "ai_build_module"]
    assert len(build_calls) == 1
    assert build_calls[0][1]["bot_id"] == "ada"
    assert build_calls[0][1]["module_type"] == "smelting_column"


def test_multi_bot_isolation_spawns_and_transfer_items(tmp_path: Path, monkeypatch: Any) -> None:
    monkeypatch.delenv("BOT_SPAWNS", raising=False)
    env_file = tmp_path / ".env"
    env_file.write_text("BOT_SPAWNS=Ada:builder, Bob:miner\n", encoding="utf-8")

    cfg_env = BridgeConfig.from_env_and_args([], env_file=env_file)
    assert cfg_env.spawn_bots == ["Ada:builder", "Bob:miner"]

    cfg_cli = BridgeConfig.from_env_and_args(["--spawn", "Cara:logistics"], env_file=env_file)
    assert cfg_cli.spawn_bots == ["Cara:logistics"]

    tool_names = {t["function"]["name"] for t in TOOL_DEFINITIONS}
    assert "transfer_items" in tool_names

    mock = MockLLMClient()
    r_dep = mock.chat([{"role": "user", "content": "Sender: Alice\nMessage: @Ada transfer 4 iron-plate to bob"}], TOOL_DEFINITIONS)
    assert len(r_dep.tool_calls) == 1 and r_dep.tool_calls[0].name == "transfer_items"
    assert r_dep.tool_calls[0].arguments == {
        "target_id": "bob",
        "item": "iron-plate",
        "count": 4,
        "direction": "deposit",
    }

    r_wd = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Cara withdraw 5 coal from nearest_chest"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_wd.tool_calls) == 1 and r_wd.tool_calls[0].name == "transfer_items"
    assert r_wd.tool_calls[0].arguments == {
        "target_id": "nearest_chest",
        "item": "coal",
        "count": 5,
        "direction": "withdraw",
    }

    rcon = _FakeRcon()
    rcon.bots["bob"]["mode"] = "autonomous"
    rcon.bots["cara"]["mode"] = "autonomous"
    agent = BridgeAgent(
        config=BridgeConfig(autonomous_interval=60.0),
        rcon=rcon,
        llm=MockLLMClient(),
        clock=lambda: 100.0,
    )
    rcon.chat_messages = [
        {"id": 1, "tick": 10, "player_index": 1, "player_name": "Alice", "message": "@Bob status", "addressed_bots": ["bob"]},
        {"id": 2, "tick": 11, "player_index": 1, "player_name": "Alice", "message": "@Ada @Cara hello", "addressed_bots": ["ada", "cara"]},
        {"id": 3, "tick": 12, "player_index": 1, "player_name": "Alice", "message": "@all stop", "addressed_bots": ["ada", "bob", "cara"]},
    ]
    res = agent.step()
    assert res["chat_handled"] == 6  # 1 + 2 + 3

    ada_msgs = " ".join(str(m.get("content", "")) for m in agent.memory.get_or_create("ada", "Ada").history)
    bob_msgs = " ".join(str(m.get("content", "")) for m in agent.memory.get_or_create("bob", "Bob").history)
    cara_msgs = " ".join(str(m.get("content", "")) for m in agent.memory.get_or_create("cara", "Cara").history)

    assert "@Bob status" in bob_msgs and "@Bob status" not in ada_msgs and "@Bob status" not in cara_msgs
    assert "@Ada @Cara hello" in ada_msgs and "@Ada @Cara hello" in cara_msgs and "@Ada @Cara hello" not in bob_msgs
    assert "@all stop" in ada_msgs and "@all stop" in bob_msgs and "@all stop" in cara_msgs


def test_combat_tools_defender_role_and_state_formatting() -> None:
    prompt = build_system_prompt("Rex", "defender")
    assert "equipping the best weapons/armor" in prompt
    assert "guard_player" in prompt
    assert "defend_area" in prompt

    tool_names = {t["function"]["name"] for t in TOOL_DEFINITIONS}
    assert {"equip_gear", "pickup_items", "defend_area", "guard_player"}.issubset(tool_names)

    compact = format_bot_state_compact(
        {
            "mode": "autonomous",
            "valid": True,
            "position": {"x": 2, "y": -3},
            "health": 180,
            "combat": {
                "weapon": "submachine-gun",
                "ammo_count": 20,
                "armor": "light-armor",
                "max_health": 250,
            },
            "inventory": [],
        }
    )
    assert "hp=180/250" in compact
    assert "gun=submachine-gun(20)" in compact
    assert "armor=light-armor" in compact

    mock = MockLLMClient()
    r_pick = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Rex pickup items"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_pick.tool_calls) == 1 and r_pick.tool_calls[0].name == "pickup_items"

    r_switch = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Rex switch to shotgun"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_switch.tool_calls) == 1
    assert r_switch.tool_calls[0].name == "equip_gear"
    assert r_switch.tool_calls[0].arguments == {"weapon": "shotgun"}

    r_def = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Rex defend the base"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_def.tool_calls) == 1 and r_def.tool_calls[0].name == "defend_area"

    rcon = _FakeRcon()
    agent = BridgeAgent(
        config=BridgeConfig(autonomous_interval=60.0),
        rcon=rcon,
        llm=mock,
        clock=lambda: 100.0,
    )
    rcon.chat_messages = [
        {
            "id": 1,
            "tick": 20,
            "player_index": 1,
            "player_name": "Alice",
            "position": {"x": 5, "y": 5},
            "message": "@Ada vakta mig",
            "addressed_bots": ["ada"],
        }
    ]
    res = agent.step()
    assert res["chat_handled"] == 1
    guard_calls = [c for c in rcon.calls if c[0] == "ai_guard_player"]
    assert len(guard_calls) == 1
    assert guard_calls[0][1]["bot_id"] == "ada"
    assert guard_calls[0][1]["player_name"] == "Alice"


def test_dual_speed_think_config_and_ollama_payload(tmp_path: Path, monkeypatch: Any) -> None:
    for var in (
        "OLLAMA_THINK",
        "OLLAMA_CHAT_THINK",
        "OLLAMA_AUTONOMOUS_THINK",
        "OLLAMA_AUTONOMOUS_NUM_PREDICT",
        "EVENT_REPLAN_COOLDOWN",
    ):
        monkeypatch.delenv(var, raising=False)

    cfg_def = BridgeConfig.from_env_and_args([], env_file=tmp_path / "missing.env")
    assert cfg_def.effective_chat_think is False
    assert cfg_def.ollama_autonomous_think is True
    assert cfg_def.ollama_autonomous_num_predict == 1536
    assert cfg_def.event_replan_cooldown == 2.0

    env_file = tmp_path / ".env"
    env_file.write_text(
        "OLLAMA_CHAT_THINK=true\nOLLAMA_AUTONOMOUS_THINK=false\n"
        "OLLAMA_AUTONOMOUS_NUM_PREDICT=99999\nEVENT_REPLAN_COOLDOWN=3.5\n",
        encoding="utf-8",
    )
    cfg_env = BridgeConfig.from_env_and_args([], env_file=env_file)
    assert cfg_env.effective_chat_think is True
    assert cfg_env.ollama_autonomous_think is False
    assert cfg_env.ollama_autonomous_num_predict == 8192
    assert cfg_env.event_replan_cooldown == 3.5

    cfg_cli = BridgeConfig.from_env_and_args(
        ["--no-chat-think", "--autonomous-think", "--autonomous-num-predict", "1024"],
        env_file=env_file,
    )
    assert cfg_cli.effective_chat_think is False
    assert cfg_cli.ollama_autonomous_think is True
    assert cfg_cli.ollama_autonomous_num_predict == 1024

    client = OllamaClient()
    captured: list[dict[str, Any]] = []

    import urllib.error

    def fake_urlopen(req: Any, timeout: float = 60.0) -> _FakeHTTPResponse:
        body = json.loads(req.data.decode("utf-8"))
        captured.append(body)
        if body.get("think") is True:
            raise urllib.error.HTTPError(
                req.full_url,
                400,
                "Bad Request",
                {},
                io.BytesIO(b'{"error":"model does not support think"}'),
            )
        return _FakeHTTPResponse(
            {
                "message": {
                    "role": "assistant",
                    "content": "Done",
                    "thinking": "step 1",
                }
            }
        )

    with patch("urllib.request.urlopen", side_effect=fake_urlopen):
        resp = client.chat([{"role": "user", "content": "Plan"}], [], think=True, num_predict=1536)

    assert len(captured) == 2
    assert captured[0]["think"] is True
    assert captured[0]["options"] == {"num_ctx": 8192, "num_predict": 1536}
    assert captured[1]["think"] is False  # automatic fallback retry
    assert resp.content == "Done"
    assert resp.thinking == "step 1"


def test_persistent_bot_plan_survives_history_trimming_and_tools() -> None:
    from bridge.tools import execute_tool_call

    mem = BotMemory("ada", "Ada", "builder", max_messages=4)
    rcon = _FakeRcon()

    res_set = execute_tool_call(
        rcon,
        "ada",
        ToolCall("set_plan", {"goal": "Build iron smelting", "steps": ["Mine ore", "Smelt plates", "Build column"]}),
        bot_memory=mem,
    )
    assert res_set["ok"] is True
    assert res_set["plan"]["steps"][0]["status"] == "in_progress"
    assert res_set["plan"]["steps"][1]["status"] == "pending"

    res_upd = execute_tool_call(
        rcon,
        "ada",
        ToolCall("update_plan_step", {"step_id": 1, "status": "done", "note": "20 ore mined"}),
        bot_memory=mem,
    )
    assert res_upd["ok"] is True
    assert res_upd["plan"]["steps"][0]["status"] == "done"
    assert res_upd["plan"]["steps"][1]["status"] == "in_progress"  # auto-promoted
    assert res_upd["plan_completed"] is False

    # Trim conversation history heavily; plan must remain intact and zero RCON traffic generated
    for i in range(6):
        mem.append({"role": "user", "content": f"msg {i}"})
        mem.append({"role": "assistant", "content": f"reply {i}"})
    assert len(mem.history) <= 4
    compact = mem.format_plan_compact()
    assert "Goal: Build iron smelting" in compact
    assert "[1:done] Mine ore (20 ore mined)" in compact
    assert "[2:in_progress] Smelt plates" in compact
    assert rcon.calls == []

    res_clr = execute_tool_call(rcon, "ada", ToolCall("clear_plan", {"reason": "finished"}), bot_memory=mem)
    assert res_clr["ok"] is True and res_clr["had_plan"] is True
    assert mem.format_plan_compact() == "none"


def test_event_driven_replanning_and_dual_speed_dispatch() -> None:
    now = [100.0]
    rcon = _FakeRcon()
    rcon.bots["ada"]["last_task_result"] = {
        "task_id": 5,
        "type": "build_module",
        "status": "completed_partial",
        "reason": "missing_materials",
        "tick": 300,
        "details": {"built": 4, "missing_items": {"stone-furnace": 2, "inserter": 4}},
    }

    seen_prompts: list[str] = []
    event_stage = [0]

    def on_event(prompt: str) -> ToolCall | list[ToolCall] | None:
        seen_prompts.append(prompt)
        if event_stage[0] == 0:
            event_stage[0] = 1
            return [
                ToolCall("set_plan", {"goal": "Finish smelting_column", "steps": ["Mine stone", "Build rest"]}),
                ToolCall("mine_resource", {"resource_name": "stone", "count": 10}),
            ]
        return None

    llm = MockLLMClient(event_action=on_event)
    cfg = BridgeConfig(
        autonomous_interval=60.0,
        event_replan_cooldown=2.0,
        ollama_chat_think=False,
        ollama_autonomous_think=True,
        ollama_autonomous_num_predict=1536,
    )
    agent = BridgeAgent(config=cfg, rcon=rcon, llm=llm, clock=lambda: now[0])

    # Chat first: must run with think=False, num_predict=None and strictly preempt event replanning
    rcon.chat_messages = [
        {
            "id": 1,
            "tick": 310,
            "player_index": 1,
            "player_name": "Alice",
            "position": {"x": 2, "y": 2},
            "message": "@Ada status",
            "addressed_bots": ["ada"],
        }
    ]
    res_chat = agent.step()
    assert res_chat["chat_handled"] == 1
    assert res_chat["autonomous_runs"] == 0
    assert res_chat["event_replans"] == 0
    assert llm.calls[0]["think"] is False
    assert llm.calls[0]["num_predict"] is None

    # Stopped/manual bots must never trigger event replanning even with a last_task_result
    rcon.bots["bob"]["last_task_result"] = {"task_id": 2, "type": "mine_resource", "status": "completed", "tick": 250}
    rcon.bots["cara"]["last_task_result"] = {"task_id": 3, "type": "move_to", "status": "completed", "tick": 260}

    # Next idle cycle (< 60s autonomous interval!): Ada's unseen task result triggers immediate [EVENT] replan!
    res_ev = agent.step()
    assert res_ev["autonomous_runs"] == 1
    assert res_ev["event_replans"] == 1
    assert len(seen_prompts) == 1
    assert "[EVENT] TaskEvent: build_module:completed_partial(missing_materials;inserter=4,stone-furnace=2)" in seen_prompts[0]
    event_calls = [c for c in llm.calls if c["think"] is True]
    assert len(event_calls) >= 1 and event_calls[0]["num_predict"] == 1536
    assert "Goal: Finish smelting_column" in agent.memory.get_or_create("ada", "Ada").format_plan_compact()
    assert any(c[0] == "ai_mine_resource" and c[1]["resource_name"] == "stone" for c in rcon.calls)

    # Same task_id/tick does not trigger again even 10s later (< 60s autonomous interval)
    now[0] += 10.0
    res_idle = agent.step()
    assert res_idle["autonomous_runs"] == 0
    assert res_idle["event_replans"] == 0

    # New task completion fires another event replan once cooldown (2s) elapsed
    now[0] += 3.0
    rcon.bots["ada"]["last_task_result"] = {
        "task_id": 6,
        "type": "mine_resource",
        "status": "completed",
        "tick": 500,
        "details": {"item": "stone", "mined": 10},
    }
    res_ev2 = agent.step()
    assert res_ev2["event_replans"] == 1
    assert "Plan: Goal: Finish smelting_column" in seen_prompts[1]


def test_milestone8_supply_scan_fetch_smelt_refuel_tools() -> None:
    from bridge.agent import format_task_result_compact
    from bridge.memory import build_system_prompt

    tool_names = {t["function"]["name"] for t in TOOL_DEFINITIONS}
    assert {"scan_nearby_items", "fetch_items", "smelt_items", "refuel_machines"}.issubset(tool_names)

    pickup_schema = next(t for t in TOOL_DEFINITIONS if t["function"]["name"] == "pickup_items")
    pickup_props = set(pickup_schema["function"]["parameters"]["properties"].keys())
    assert {"x", "y", "anchor", "equip", "item", "radius"}.issubset(pickup_props)

    sys_prompt = build_system_prompt("Ada", "builder")
    assert "scan_nearby_items" in sys_prompt
    assert "fetch_items" in sys_prompt
    assert "smelt_items" in sys_prompt

    assert format_task_result_compact(
        {
            "type": "fetch_items",
            "status": "completed_partial",
            "reason": "insufficient_supply",
            "details": {"item": "iron-plate", "collected": 10, "requested": 14},
        }
    ) == "fetch_items:completed_partial(insufficient_supply;collected=iron-plate:10/14)"
    assert format_task_result_compact(
        {"type": "refuel_machines", "status": "completed", "details": {"refueled": 3}}
    ) == "refuel_machines:completed(refueled=3)"

    mock = MockLLMClient()
    r_scan = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nSenderPos: (20, -10)\nMessage: @Ada scan chests for weapons"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_scan.tool_calls) == 1
    assert r_scan.tool_calls[0].name == "scan_nearby_items"
    assert r_scan.tool_calls[0].arguments == {"category": "combat", "x": 20.0, "y": -10.0}

    r_fetch = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Ada fetch 12 iron-plate"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_fetch.tool_calls) == 1 and r_fetch.tool_calls[0].name == "fetch_items"
    assert r_fetch.tool_calls[0].arguments == {"item": "iron-plate", "count": 12}

    # Verify fetch/withdraw ... from ... still dispatches transfer_items withdraw
    r_wd = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Ada withdraw 5 coal from nearest_chest"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_wd.tool_calls) == 1 and r_wd.tool_calls[0].name == "transfer_items"

    r_smelt = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Ada smelt 8 copper-plate"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_smelt.tool_calls) == 1
    assert r_smelt.tool_calls[0].name == "smelt_items"
    assert r_smelt.tool_calls[0].arguments == {"item": "copper-plate", "count": 8}

    r_refuel = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Ada refuel machines"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_refuel.tool_calls) == 1 and r_refuel.tool_calls[0].name == "refuel_machines"

    rcon = _FakeRcon()
    agent = BridgeAgent(config=BridgeConfig(autonomous_interval=60.0), rcon=rcon, llm=mock, clock=lambda: 100.0)
    rcon.chat_messages = [
        {
            "id": 1,
            "tick": 30,
            "player_index": 1,
            "player_name": "Alice",
            "position": {"x": 20, "y": -10},
            "message": "@Ada fetch 10 iron-plate",
            "addressed_bots": ["ada"],
        }
    ]
    res = agent.step()
    assert res["chat_handled"] == 1
    assert any(c[0] == "ai_fetch_items" and c[1]["item"] == "iron-plate" and c[1]["count"] == 10 for c in rcon.calls)


def test_milestone9_autonomous_build_resume_ghosts_and_analyze_bom() -> None:
    from bridge.agent import format_task_result_compact
    from bridge.memory import build_system_prompt

    tool_names = {t["function"]["name"] for t in TOOL_DEFINITIONS}
    assert {"resume_ghosts", "analyze_bom"}.issubset(tool_names)

    build_schema = next(t for t in TOOL_DEFINITIONS if t["function"]["name"] == "build_module")
    build_props = set(build_schema["function"]["parameters"]["properties"].keys())
    assert {"auto_supply", "supply_radius"}.issubset(build_props)

    sys_prompt = build_system_prompt("Ada", "builder")
    assert "resume_ghosts" in sys_prompt
    assert "analyze_bom" in sys_prompt
    assert "auto_supply=true" in sys_prompt

    assert (
        format_task_result_compact(
            {"type": "build_module", "status": "completed", "details": {"built": 9, "supply_steps": 6}}
        )
        == "build_module:completed(built=9;supply_steps=6)"
    )

    mock = MockLLMClient()
    r_resume = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nSenderPos: (14, -6)\nMessage: @Ada finish blueprints here"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_resume.tool_calls) == 1
    assert r_resume.tool_calls[0].name == "resume_ghosts"
    assert r_resume.tool_calls[0].arguments == {"x": 14.0, "y": -6.0}

    r_bom = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nSenderPos: (14, -6)\nMessage: @Ada what is missing here?"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_bom.tool_calls) == 1
    assert r_bom.tool_calls[0].name == "analyze_bom"
    assert r_bom.tool_calls[0].arguments == {"x": 14.0, "y": -6.0}

    rcon = _FakeRcon()
    agent = BridgeAgent(config=BridgeConfig(autonomous_interval=60.0), rcon=rcon, llm=mock, clock=lambda: 100.0)
    rcon.chat_messages = [
        {
            "id": 1,
            "tick": 40,
            "player_index": 1,
            "player_name": "Alice",
            "position": {"x": 14, "y": -6},
            "message": "@Ada finish blueprints",
            "addressed_bots": ["ada"],
        }
    ]
    res = agent.step()
    assert res["chat_handled"] == 1
    assert any(c[0] == "ai_resume_ghosts" and c[1]["x"] == 14.0 and c[1]["y"] == -6.0 for c in rcon.calls)


def test_milestone10_team_coordination_requests_and_autonomous_context() -> None:
    from bridge.agent import format_requests_compact, format_task_result_compact

    tool_names = {t["function"]["name"] for t in TOOL_DEFINITIONS}
    assert {"request_items", "fulfill_request", "list_requests", "cancel_request", "get_team_status"}.issubset(tool_names)

    assert (
        format_task_result_compact(
            {
                "type": "fulfill_request",
                "status": "completed",
                "details": {"item": "iron-plate", "delivered": 12, "requester": "ada"},
            }
        )
        == "fulfill_request:completed(delivered=iron-platex12->ada)"
    )

    assert (
        format_requests_compact(
            {
                "ok": True,
                "requests": [
                    {
                        "id": 3,
                        "status": "open",
                        "priority": "high",
                        "requester_bot_id": "ada",
                        "item": "iron-plate",
                        "remaining": 12,
                    }
                ],
            }
        )
        == "#3 open high ada: iron-plate x12"
    )

    mock = MockLLMClient()
    r_req = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Ada request 12 iron-plate"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_req.tool_calls) == 1
    assert r_req.tool_calls[0].name == "request_items"
    assert r_req.tool_calls[0].arguments == {"item": "iron-plate", "count": 12, "priority": "high"}

    r_ful = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Cara fulfill request"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_ful.tool_calls) == 1 and r_ful.tool_calls[0].name == "fulfill_request"

    # Autonomous multi-bot prompt receives TeamRequests automatically when >= 2 bots exist
    rcon = _FakeRcon()
    rcon.bots["bob"]["mode"] = "autonomous"
    rcon.bots["bob"]["role"] = "logistics"

    class _TeamRcon(_FakeRcon):
        def execute_json(self, command: str, payload: dict[str, Any] | None = None) -> dict[str, Any]:
            if command == "ai_list_requests":
                self.calls.append((command, payload))
                return {
                    "ok": True,
                    "requests": [
                        {
                            "id": 1,
                            "status": "open",
                            "priority": "high",
                            "requester_bot_id": "ada",
                            "item": "iron-plate",
                            "remaining": 20,
                        }
                    ],
                }
            return super().execute_json(command, payload)

    team_rcon = _TeamRcon()
    team_rcon.bots["bob"]["mode"] = "autonomous"
    team_rcon.bots["bob"]["role"] = "logistics"
    seen_prompts: list[str] = []

    def on_auto(prompt: str) -> ToolCall | None:
        seen_prompts.append(prompt)
        if "role=logistics" in prompt or "Bob" in prompt or "TeamRequests: #1" in prompt:
            return ToolCall("fulfill_request", {})
        return None

    agent = BridgeAgent(
        config=BridgeConfig(autonomous_interval=20.0),
        rcon=team_rcon,
        llm=MockLLMClient(autonomous_action=on_auto),
        clock=lambda: 100.0,
    )
    res = agent.step()
    assert res["autonomous_runs"] == 2
    assert any("TeamRequests: #1 open high ada: iron-plate x20" in p for p in seen_prompts)
    assert any(c[0] == "ai_fulfill_request" and c[1]["bot_id"] == "bob" for c in team_rcon.calls)
