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
    agent.close()
    assert res["autonomous_runs"] == 2
    assert any("TeamRequests: #1 open high ada: iron-plate x20" in p for p in seen_prompts)
    assert any(c[0] == "ai_fulfill_request" and c[1]["bot_id"] == "bob" for c in team_rcon.calls)


def test_fast_path_matcher_and_multi_clause_fallthrough() -> None:
    from bridge.fast_path import match_fast_path

    # English & Swedish urgent single-intent orders match directly without LLM
    fp_stop = match_fast_path("@all stop!", "Alice", {"x": 10, "y": -5}, bot_names=["Ada", "Bob"])
    assert fp_stop is not None and fp_stop.tool_call.name == "stop"

    fp_sv_stop = match_fast_path("Ada, stopp", "Alice", {"x": 10, "y": -5}, bot_names=["Ada"])
    assert fp_sv_stop is not None and fp_sv_stop.tool_call.name == "stop"

    fp_come = match_fast_path("@Ada come here", "Alice", {"x": 14.5, "y": -3.0}, bot_names=["Ada"])
    assert fp_come is not None and fp_come.tool_call.name == "move_to"
    assert fp_come.tool_call.arguments == {"x": 14.5, "y": -3.0}

    fp_follow = match_fast_path("@Ada follow me!", "Alice", None, bot_names=["Ada"])
    assert fp_follow is not None and fp_follow.tool_call.name == "follow_player"

    fp_guard = match_fast_path("@Rex guard me", "Alice", None, bot_names=["Rex"])
    assert fp_guard is not None and fp_guard.tool_call.name == "guard_player"

    fp_auto = match_fast_path("@Ada autonomous", "Alice", None, bot_names=["Ada"])
    assert fp_auto is not None and fp_auto.tool_call.arguments == {"mode": "autonomous"}

    # Multi-clause or complex commands MUST fall through to LLM (return None)
    assert match_fast_path("@Ada stop and follow me", "Alice", {"x": 1, "y": 2}, bot_names=["Ada"]) is None
    assert match_fast_path("@Ada come here, then build smelting_column", "Alice", {"x": 1, "y": 2}, bot_names=["Ada"]) is None
    assert match_fast_path("@Ada smelt 20 iron-plate", "Alice", {"x": 1, "y": 2}, bot_names=["Ada"]) is None


def test_parallel_async_workers_preemption_and_status_lifecycle() -> None:
    import threading
    import time

    from bridge.rcon import RconClient

    # Verify RconClient exposes a re-entrant thread lock
    rc = RconClient()
    assert hasattr(rc, "_lock")

    rcon = _FakeRcon()
    rcon.bots["bob"]["mode"] = "autonomous"
    rcon.bots["bob"]["role"] = "miner"

    ada_started = threading.Event()
    release_ada = threading.Event()
    calls_lock = threading.Lock()
    concurrent_active = [0]
    max_concurrent = [0]

    class _SlowParallelLLM:
        def chat(
            self,
            messages: list[dict[str, Any]],
            tools: list[dict[str, Any]],
            *,
            think: bool | None = None,
            num_predict: int | None = None,
        ) -> Any:
            from bridge.ollama import ChatResponse

            user_txt = str(messages[-1].get("content") or "")
            with calls_lock:
                concurrent_active[0] += 1
                if concurrent_active[0] > max_concurrent[0]:
                    max_concurrent[0] = concurrent_active[0]
            try:
                if "pos=(0.0,0.0)" in user_txt:
                    ada_started.set()
                    release_ada.wait(timeout=2.0)
                    return ChatResponse(content="", tool_calls=[ToolCall("craft_item", {"recipe_name": "iron-gear-wheel", "count": 1})])
                time.sleep(0.05)
                if messages[-1].get("role") == "tool":
                    return ChatResponse(content="", tool_calls=[])
                return ChatResponse(content="", tool_calls=[ToolCall("mine_resource", {"resource_name": "coal", "count": 3})])
            finally:
                with calls_lock:
                    concurrent_active[0] -= 1

    cfg = BridgeConfig(autonomous_interval=20.0, fast_path_enabled=True, max_workers=4, callout_cooldown=120.0)
    agent = BridgeAgent(config=cfg, rcon=rcon, llm=_SlowParallelLLM(), clock=lambda: 100.0)
    try:
        # Dispatch both Ada and Bob concurrently
        step_res = agent.step_async()
        assert step_res["autonomous_runs"] == 2
        assert ada_started.wait(timeout=1.5)

        # While Ada is still blocked waiting on slow Ollama, urgent @Ada stop executes immediately on fast-path!
        rcon.chat_messages = [
            {
                "id": 1,
                "tick": 100,
                "player_index": 1,
                "player_name": "Alice",
                "position": {"x": 5, "y": 5},
                "message": "@Ada stop",
                "addressed_bots": ["ada"],
            }
        ]
        chat_res = agent.step_async()
        assert chat_res["chat_handled"] == 1
        assert agent.stats["fast_path_handled"] == 1
        assert any(c[0] == "ai_stop" and c[1].get("bot_id") == "ada" for c in rcon.calls)

        # Now release Ada's slow autonomous LLM response -> must be discarded as stale (no ai_craft_item sent!)
        release_ada.set()
        agent.close()

        assert max_concurrent[0] >= 2
        assert not any(c[0] == "ai_craft_item" for c in rcon.calls)
        assert any(c[0] == "ai_mine_resource" and c[1].get("bot_id") == "bob" for c in rcon.calls)
        status_calls = [c[1] for c in rcon.calls if c[0] == "ai_set_status"]
        assert any(s.get("status") == "Thinking..." for s in status_calls)
        assert any(s.get("status") == "" for s in status_calls)
    finally:
        release_ada.set()
        agent.close()


def test_role_personas_and_situational_callouts() -> None:
    from bridge.memory import ROLE_PERSONAS

    for role_name in ("builder", "miner", "logistics", "defender", "general"):
        assert role_name in ROLE_PERSONAS
        p = build_system_prompt("Ada", role_name)
        assert "Personality:" in p

    class _BrownoutRcon(_FakeRcon):
        def execute_json(self, command: str, payload: dict[str, Any] | None = None) -> dict[str, Any]:
            if command == "ai_get_factory_summary":
                self.calls.append((command, payload))
                return {
                    "ok": True,
                    "power": {"production_kw": 900, "consumption_kw": 1200, "satisfaction": 0.65},
                    "production": [],
                    "nearest_resources": {},
                    "entity_counts": {},
                }
            return super().execute_json(command, payload)

    now = [100.0]
    rcon = _BrownoutRcon()
    seen_prompts: list[str] = []

    def on_auto(prompt: str) -> ToolCall | None:
        seen_prompts.append(prompt)
        return None

    agent = BridgeAgent(
        config=BridgeConfig(autonomous_interval=10.0, callout_cooldown=120.0),
        rcon=rcon,
        llm=MockLLMClient(autonomous_action=on_auto),
        clock=lambda: now[0],
    )
    try:
        res1 = agent.step()
        assert res1["autonomous_runs"] == 1
        assert agent.stats["callouts"] == 1
        assert "SituationalAlert: Factory power satisfaction dropped to 65%" in seen_prompts[0]

        # Within cooldown (now + 30s < 120s), no second callout fires
        now[0] += 30.0
        agent.step()
        assert agent.stats["callouts"] == 1
        assert "SituationalAlert:" not in seen_prompts[1]
    finally:
        agent.close()


def test_stage2_routing_maintenance_research_and_landmarks() -> None:
    from bridge.agent import format_factory_summary_compact, format_landmarks_compact, format_task_result_compact

    tool_names = {t["function"]["name"] for t in TOOL_DEFINITIONS}
    assert {
        "connect_belts",
        "extend_power",
        "connect_pipes",
        "repair_and_rebuild",
        "fortify_area",
        "set_research",
        "supply_labs",
        "set_landmark",
        "list_landmarks",
        "delete_landmark",
    }.issubset(tool_names)

    assert (
        format_task_result_compact(
            {"type": "repair_and_rebuild", "status": "completed", "details": {"repaired": 3, "rebuilt": 1}}
        )
        == "repair_and_rebuild:completed(repaired=3,rebuilt=1)"
    )
    assert (
        format_task_result_compact(
            {"type": "fortify_area", "status": "completed", "details": {"turrets_built": 2, "ammo_loaded": 30}}
        )
        == "fortify_area:completed(turrets=2,ammo=30)"
    )
    assert (
        format_task_result_compact(
            {"type": "supply_labs", "status": "completed", "details": {"packs_loaded": 20}}
        )
        == "supply_labs:completed(packs_loaded=20)"
    )

    f_str = format_factory_summary_compact(
        {
            "ok": True,
            "power": {"production_kw": 900, "consumption_kw": 300, "satisfaction": 1.0},
            "production": [],
            "nearest_resources": {},
            "entity_counts": {},
            "research": {"current": None, "labs": 2, "available": ["automation", "logistics"]},
            "maintenance": {"damaged_count": 2, "destroyed_count": 1},
        }
    )
    assert "tech=none labs=2 avail=[automation,logistics]" in f_str
    assert "maint=dmg:2/lost:1" in f_str

    assert (
        format_landmarks_compact(
            {"ok": True, "landmarks": [{"name": "armory", "position": {"x": 12, "y": -4}}]}
        )
        == "armory@(12,-4)"
    )

    mock = MockLLMClient()
    r_belt = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Ada connect belts from iron_mine to main_smelters"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_belt.tool_calls) == 1
    assert r_belt.tool_calls[0].name == "connect_belts"
    assert r_belt.tool_calls[0].arguments == {"from": "iron_mine", "to": "main_smelters"}

    r_rep = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nSenderPos: (8, -2)\nMessage: @Ada repair base"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_rep.tool_calls) == 1 and r_rep.tool_calls[0].name == "repair_and_rebuild"

    r_res = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nMessage: @Ada research automation"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_res.tool_calls) == 1
    assert r_res.tool_calls[0].name == "set_research"
    assert r_res.tool_calls[0].arguments == {"technology": "automation"}

    r_lm = mock.chat(
        [{"role": "user", "content": "Sender: Alice\nSenderPos: (5, 9)\nMessage: @Ada save landmark armory"}],
        TOOL_DEFINITIONS,
    )
    assert len(r_lm.tool_calls) == 1
    assert r_lm.tool_calls[0].name == "set_landmark"
    assert r_lm.tool_calls[0].arguments == {"landmark_name": "armory", "x": 5.0, "y": 9.0}

    class _Stage2Rcon(_FakeRcon):
        def execute_json(self, command: str, payload: dict[str, Any] | None = None) -> dict[str, Any]:
            if command == "ai_list_landmarks":
                self.calls.append((command, payload))
                return {"ok": True, "landmarks": [{"name": "armory", "position": {"x": 12, "y": -4}}]}
            if command == "ai_get_factory_summary":
                self.calls.append((command, payload))
                return {
                    "ok": True,
                    "power": {"production_kw": 900, "consumption_kw": 300, "satisfaction": 1.0},
                    "production": [],
                    "nearest_resources": {},
                    "entity_counts": {},
                    "research": {"current": None, "labs": 2, "available": ["automation"]},
                    "maintenance": {"damaged_count": 3, "destroyed_count": 1},
                }
            return super().execute_json(command, payload)

    seen_prompts: list[str] = []

    def on_auto(prompt: str) -> ToolCall | None:
        seen_prompts.append(prompt)
        return None

    agent = BridgeAgent(
        config=BridgeConfig(autonomous_interval=10.0, callout_cooldown=120.0),
        rcon=_Stage2Rcon(),
        llm=MockLLMClient(autonomous_action=on_auto),
        clock=lambda: 100.0,
    )
    try:
        res = agent.step()
        assert res["autonomous_runs"] == 1
        assert agent.stats["callouts"] == 1
        assert "Landmarks: armory@(12,-4)" in seen_prompts[0]
        assert "Base maintenance alert: 3 damaged and 1 destroyed" in seen_prompts[0]
    finally:
        agent.close()


def test_stage3_dynamic_tool_filtering_preserves_cross_role_intent() -> None:
    from bridge.tools import select_tools

    all_tools = select_tools("builder", "", enabled=False)
    assert len(all_tools) == len(TOOL_DEFINITIONS) == 46

    # Routine autonomous turns receive focused role subsets (far smaller than all 46 tools)
    builder_auto = select_tools("builder", "Goal: Expand iron", has_team=False, enabled=True)
    builder_names = {t["function"]["name"] for t in builder_auto}
    assert 15 <= len(builder_auto) <= 27
    assert {"build_module", "build_outpost", "connect_belts", "repair_and_rebuild", "upgrade_area", "get_factory_summary"}.issubset(builder_names)
    assert "fortify_area" not in builder_names and "set_research" not in builder_names

    defender_auto = select_tools("defender", "", has_team=False, enabled=True)
    defender_names = {t["function"]["name"] for t in defender_auto}
    assert len(defender_auto) <= 22
    assert {"equip_gear", "defend_area", "guard_player", "fortify_area"}.issubset(defender_names)
    assert "smelt_items" not in defender_names

    # Cross-role natural chat requests dynamically unlock matching capability groups!
    cross_combat = select_tools(
        "builder",
        "Ada, i kistan bredvid mig ligger ett hagelgevär, ta det och skjut biters",
        enabled=True,
    )
    cross_combat_names = {t["function"]["name"] for t in cross_combat}
    assert {"scan_nearby_items", "fetch_items", "equip_gear", "defend_area", "guard_player"}.issubset(cross_combat_names)

    cross_research = select_tools(
        "defender",
        "Rex, please research automation and supply labs with science packs",
        enabled=True,
    )
    cross_research_names = {t["function"]["name"] for t in cross_research}
    assert {"set_research", "supply_labs"}.issubset(cross_research_names)

    # State signal: bot in vehicle unlocks vehicle tools even on defender
    in_car = select_tools("defender", "", state={"vehicle": {"name": "car"}}, enabled=True)
    assert {"enter_vehicle", "exit_vehicle"}.issubset({t["function"]["name"] for t in in_car})


def test_stage3_openai_compat_backend_and_reasoning_fallback() -> None:
    from bridge.openai_compat import OpenAICompatClient, normalize_chat_completions_url

    assert normalize_chat_completions_url("https://api.openai.com/v1") == "https://api.openai.com/v1/chat/completions"
    assert (
        normalize_chat_completions_url("https://generativelanguage.googleapis.com/v1beta/openai")
        == "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
    )
    assert (
        normalize_chat_completions_url("https://openrouter.ai/api/v1/chat/completions")
        == "https://openrouter.ai/api/v1/chat/completions"
    )

    client = OpenAICompatClient(
        url="https://api.openai.com/v1",
        model="gpt-4o-mini",
        api_key="sk-test-secret",
        think=True,
        reasoning_effort="medium",
    )

    messages = [
        {"role": "system", "content": "sys"},
        {"role": "user", "content": "check state"},
        {
            "role": "assistant",
            "content": "",
            "tool_calls": [{"function": {"name": "get_state", "arguments": {}}}],
        },
        {"role": "tool", "name": "get_state", "content": '{"ok":true}'},
    ]

    captured_reqs: list[tuple[dict[str, str], dict[str, Any]]] = []

    def fake_urlopen(req: Any, timeout: float = 0) -> _FakeHTTPResponse:
        import urllib.error

        headers = {k.lower(): v for k, v in req.header_items()}
        body = json.loads(req.data.decode("utf-8"))
        captured_reqs.append((headers, body))
        if len(captured_reqs) == 1:
            raise urllib.error.HTTPError(
                req.full_url,
                400,
                "Bad Request",
                {},
                io.BytesIO(b'{"error":{"message":"Unsupported parameter: reasoning_effort"}}'),
            )
        return _FakeHTTPResponse(
            {
                "choices": [
                    {
                        "message": {
                            "role": "assistant",
                            "content": "Checking now.",
                            "reasoning_content": "verified state",
                            "tool_calls": [
                                {
                                    "id": "call_srv_1",
                                    "type": "function",
                                    "function": {
                                        "name": "move_to",
                                        "arguments": '{"x":3,"y":-4}',
                                    },
                                }
                            ],
                        }
                    }
                ]
            }
        )

    with patch("urllib.request.urlopen", side_effect=fake_urlopen):
        resp = client.chat(messages, [{"type": "function", "function": {"name": "move_to"}}], think=True, num_predict=1024)

    assert len(captured_reqs) == 2
    hdrs0, body0 = captured_reqs[0]
    assert hdrs0["authorization"] == "Bearer sk-test-secret"
    assert body0["reasoning_effort"] == "medium"
    assert body0["max_tokens"] == 1024
    # Converted assistant tool_calls carry id + JSON arguments, paired with tool_call_id on tool msg
    assert body0["messages"][2]["tool_calls"][0]["id"] == "call_1"
    assert body0["messages"][2]["tool_calls"][0]["function"]["arguments"] == "{}"
    assert body0["messages"][3]["tool_call_id"] == "call_1"
    # Second request dropped reasoning_effort after HTTP 400 fallback
    assert "reasoning_effort" not in captured_reqs[1][1]
    assert resp.content == "Checking now."
    assert resp.thinking == "verified state"
    assert len(resp.tool_calls) == 1
    assert resp.tool_calls[0].name == "move_to"
    assert resp.tool_calls[0].arguments == {"x": 3, "y": -4}


def test_stage3_config_and_hybrid_dual_model_dispatch(tmp_path: Path, monkeypatch: Any) -> None:
    from bridge.main import build_chat_backend
    from bridge.openai_compat import OpenAICompatClient

    for var in (
        "DYNAMIC_TOOLS_ENABLED",
        "LLM_BACKEND",
        "OPENAI_BASE_URL",
        "OPENAI_API_KEY",
        "OPENAI_MODEL",
        "OPENAI_REASONING_EFFORT",
        "PLANNER_LLM_BACKEND",
        "PLANNER_LLM_URL",
        "PLANNER_LLM_MODEL",
        "PLANNER_LLM_API_KEY",
        "PLANNER_LLM_REASONING_EFFORT",
    ):
        monkeypatch.delenv(var, raising=False)

    env_file = tmp_path / ".env"
    env_file.write_text(
        "DYNAMIC_TOOLS_ENABLED=false\n"
        "LLM_BACKEND=ollama\n"
        "OLLAMA_MODEL=gemma4:12b\n"
        "PLANNER_LLM_BACKEND=openai\n"
        "PLANNER_LLM_URL=https://openrouter.ai/api/v1\n"
        "PLANNER_LLM_MODEL=openai/o3-mini\n"
        "PLANNER_LLM_API_KEY=sk-or-test\n"
        "PLANNER_LLM_REASONING_EFFORT=high\n",
        encoding="utf-8",
    )
    cfg = BridgeConfig.from_env_and_args([], env_file=env_file)
    assert cfg.dynamic_tools_enabled is False
    assert cfg.llm_backend == "ollama"
    assert cfg.planner_backend == "openai"

    primary = build_chat_backend(cfg, planner=False)
    planner = build_chat_backend(cfg, planner=True)
    assert isinstance(primary, OllamaClient)
    assert isinstance(planner, OpenAICompatClient)
    assert planner.model == "openai/o3-mini"
    assert planner.api_key == "sk-or-test"
    assert planner.reasoning_effort == "high"

    # Verify hybrid routing: chat -> fast chat_llm; autonomous -> planner_llm (with trimmed tools when enabled)
    now = [100.0]
    rcon = _FakeRcon()
    rcon.bots["ada"]["role"] = "builder"
    chat_llm = MockLLMClient()
    planner_calls: list[int] = []

    class _RecordingPlannerLLM:
        def chat(
            self,
            messages: list[dict[str, Any]],
            tools: list[dict[str, Any]],
            *,
            think: bool | None = None,
            num_predict: int | None = None,
        ) -> Any:
            from bridge.ollama import ChatResponse

            planner_calls.append(len(tools))
            return ChatResponse(content="", tool_calls=[])

    agent = BridgeAgent(
        config=BridgeConfig(autonomous_interval=10.0, dynamic_tools_enabled=True, fast_path_enabled=False),
        rcon=rcon,
        llm=chat_llm,
        planner_llm=_RecordingPlannerLLM(),
        clock=lambda: now[0],
    )
    try:
        rcon.chat_messages = [
            {
                "id": 1,
                "tick": 10,
                "player_index": 1,
                "player_name": "Alice",
                "position": {"x": 2, "y": 2},
                "message": "@Ada status",
                "addressed_bots": ["ada"],
            }
        ]
        res_chat = agent.step()
        assert res_chat["chat_handled"] == 1
        assert len(chat_llm.calls) == 2  # tool request + final summary
        assert len(planner_calls) == 0

        res_auto = agent.step()
        assert res_auto["autonomous_runs"] == 1
        assert len(planner_calls) == 1
        assert planner_calls[0] < len(TOOL_DEFINITIONS)
    finally:
        agent.close()


def test_v14_pings_fast_path_alerts_and_tools() -> None:
    from bridge.fast_path import match_fast_path
    from bridge.tools import CORE_TOOLS, select_tools

    # 1. dump_excess is always in CORE_TOOLS
    assert "dump_excess" in CORE_TOOLS

    # 2. PingPos / LastPingPos chat prompt formatting
    prompt_inline = BridgeAgent._build_chat_prompt(
        {
            "player_name": "Alice",
            "player_index": 1,
            "position": {"x": 0, "y": 0},
            "ping_position": {"x": 42.5, "y": -18.0},
            "message": "@Ada [gps=42.5,-18.0] build here",
        },
        {"mode": "autonomous", "valid": True, "position": {"x": 1, "y": 2}, "inventory": []},
    )
    assert "PingPos: (42.5, -18.0)" in prompt_inline

    prompt_last = BridgeAgent._build_chat_prompt(
        {
            "player_name": "Alice",
            "player_index": 1,
            "position": {"x": 0, "y": 0},
            "last_ping": {"position": {"x": 10.0, "y": 20.0}, "age_ticks": 300},
            "message": "@Ada defend there",
        },
        {"mode": "autonomous", "valid": True, "position": {"x": 1, "y": 2}, "inventory": []},
    )
    assert "LastPingPos: (10.0, 20.0) (5s ago)" in prompt_last

    # 3. Fast-path inline GPS move vs complex LLM delegation + dump junk
    fp_ping = match_fast_path("@Ada [gps=15,-22] kom hit", "Alice", {"x": 0, "y": 0}, bot_names=["Ada"], ping_pos={"x": 15.0, "y": -22.0})
    assert fp_ping is not None
    assert fp_ping.tool_call.name == "move_to"
    assert fp_ping.tool_call.arguments == {"x": 15.0, "y": -22.0}

    fp_complex = match_fast_path("@Ada [gps=15,-22] bygg smältverk här", "Alice", {"x": 0, "y": 0}, bot_names=["Ada"], ping_pos={"x": 15.0, "y": -22.0})
    assert fp_complex is None

    fp_dump = match_fast_path("Ada, dumpa skräp", "Alice", {"x": 0, "y": 0}, bot_names=["Ada"])
    assert fp_dump is not None
    assert fp_dump.tool_call.name == "dump_excess"

    # 4. select_tools keywords & has_corpse state signal
    def _names(subset: list[dict[str, Any]]) -> set[str]:
        return {t["function"]["name"] for t in subset}

    assert "upgrade_area" in _names(select_tools("miner", "uppgradera ugnar och band", enabled=True))
    assert "patrol_landmarks" in _names(select_tools("general", "patrullera våra landmärken", enabled=True))
    assert "recover_corpse" in _names(select_tools("builder", "", state={"has_corpse": True}, enabled=True))

    # 5. format_bot_state_compact & situational alerts for low slots / corpse
    compact = format_bot_state_compact(
        {
            "mode": "autonomous",
            "valid": True,
            "position": {"x": 0, "y": 0},
            "inventory_free_slots": 4,
            "inventory_total_slots": 80,
            "has_corpse": True,
            "corpse_position": {"x": -30, "y": 12},
            "inventory": [],
        }
    )
    assert "free_slots=4/80" in compact
    assert "corpse=(-30,12)" in compact

    rcon = _FakeRcon()
    agent = BridgeAgent(BridgeConfig(callout_cooldown=60.0), rcon, MockLLMClient())
    try:
        alert_corpse = agent._build_situational_alert(
            "rex",
            "defender",
            {"valid": True, "has_corpse": True, "corpse_position": {"x": -10, "y": 5}, "combat": {"in_combat": False}},
            {"ok": True},
            "autonomous",
            None,
        )
        assert alert_corpse is not None and "recover_corpse" in alert_corpse

        alert_bag = agent._build_situational_alert(
            "ada",
            "builder",
            {"valid": True, "inventory_free_slots": 3, "inventory_total_slots": 80, "combat": {"in_combat": False}},
            {"ok": True},
            "autonomous",
            None,
        )
        assert alert_bag is not None and "unfiltered chests" in alert_bag
    finally:
        agent.close()

    # 6. MockLLMClient handles v1.4 commands deterministically
    mock = MockLLMClient()
    r_dump = mock.chat([{"role": "user", "content": "Message: dumpa skräp"}], TOOL_DEFINITIONS)
    assert r_dump.tool_calls and r_dump.tool_calls[0].name == "dump_excess"

    r_upg = mock.chat(
        [{"role": "user", "content": "PingPos: (25.0, -14.0) (inline map ping)\nMessage: uppgradera här"}],
        TOOL_DEFINITIONS,
    )
    assert r_upg.tool_calls and r_upg.tool_calls[0].name == "upgrade_area"
    assert r_upg.tool_calls[0].arguments == {"x": 25.0, "y": -14.0}

    r_pat = mock.chat([{"role": "user", "content": "Message: patrullera"}], TOOL_DEFINITIONS)
    assert r_pat.tool_calls and r_pat.tool_calls[0].name == "patrol_landmarks"

    r_corpse = mock.chat([{"role": "user", "content": "Message: hämta lik"}], TOOL_DEFINITIONS)
    assert r_corpse.tool_calls and r_corpse.tool_calls[0].name == "recover_corpse"


def test_v15_outpost_tools_and_manual_plan_continuation() -> None:
    from bridge.ollama import ChatResponse
    from bridge.tools import execute_tool_call, select_tools

    # 1. Dynamic tool filter includes build_outpost on Swedish/English outpost keywords
    names_miner = {t["function"]["name"] for t in select_tools("logistics", "etablera en gruvutpost med smälteri och kistor", enabled=True)}
    assert "build_outpost" in names_miner

    # 2. MockLLMClient parses Swedish outpost request with PingPos, defense & smelting
    mock = MockLLMClient()
    resp = mock.chat(
        [{"role": "user", "content": "PingPos: (30.0, -40.0) (inline map ping)\nMessage: etablera en liten utpost med smälteri, kistor och försvar"}],
        TOOL_DEFINITIONS,
    )
    assert resp.tool_calls and resp.tool_calls[0].name == "build_outpost"
    assert resp.tool_calls[0].arguments["anchor"] == "ping"
    assert resp.tool_calls[0].arguments["size"] == "small"
    assert resp.tool_calls[0].arguments["include_smelting"] is True
    assert resp.tool_calls[0].arguments["include_chests"] is True
    assert resp.tool_calls[0].arguments["include_defense"] is True

    # 3. Player-initiated plans continue via [EVENT] even in manual mode, then stay idle once cleared
    rcon = _FakeRcon()
    rcon.bots["ada"]["mode"] = "manual"
    rcon.bots["bob"]["mode"] = "manual"
    now = [100.0]
    event_prompts: list[str] = []

    class _ManualPlanLLM:
        def chat(self, messages: list[dict[str, Any]], tools: list[dict[str, Any]], *, think: Any = None, num_predict: Any = None) -> ChatResponse:
            last = str(messages[-1].get("content") or "")
            if last.startswith("[EVENT]"):
                event_prompts.append(last)
            return ChatResponse(content="", tool_calls=[])

    agent = BridgeAgent(
        BridgeConfig(autonomous_interval=5.0, event_replan_cooldown=0.0, fast_path_enabled=False),
        rcon,
        _ManualPlanLLM(),
        clock=lambda: now[0],
    )
    try:
        # Step 1: manual bot without a player plan does NOT run autonomous or event turns
        rcon.bots["bob"]["last_task_result"] = {"task_id": 1, "type": "move_to", "status": "completed", "tick": 10}
        res_idle = agent.step()
        assert res_idle["autonomous_runs"] == 0 and res_idle["event_replans"] == 0

        # Step 2: create a player-issued plan on bob
        mem = agent.memory.get_or_create("bob", "Bob", "miner")
        execute_tool_call(
            rcon,
            "bob",
            ToolCall("set_plan", {"goal": "Build outpost", "steps": ["Build drills", "Add chests"]}),
            issued_by="Alice",
            bot_memory=mem,
        )
        assert mem.has_unfinished_player_plan() is True

        # New task completion event while in manual mode triggers [EVENT] continuation!
        rcon.bots["bob"]["last_task_result"] = {"task_id": 2, "type": "build_module", "status": "completed", "tick": 25}
        now[0] = 110.0
        res_cont = agent.step()
        assert res_cont["event_replans"] == 1
        assert len(event_prompts) == 1
        assert "Manual mode:" in event_prompts[0]

        # Once player plan is cleared, periodic ticks stay silent in manual mode
        execute_tool_call(rcon, "bob", ToolCall("clear_plan", {"reason": "done"}), issued_by="Alice", bot_memory=mem)
        assert mem.has_unfinished_player_plan() is False
        rcon.bots["bob"]["last_task_result"] = {"task_id": 3, "type": "fortify_area", "status": "completed", "tick": 40}
        now[0] = 120.0
        res_after = agent.step()
        assert res_after["autonomous_runs"] == 0 and res_after["event_replans"] == 0
    finally:
        agent.close()
