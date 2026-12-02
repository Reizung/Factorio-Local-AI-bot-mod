#!/usr/bin/env python3
"""Headless Factorio 2.1 test runner for the ai-companion mod and Python bridge."""

from __future__ import annotations

import argparse
import configparser
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any


REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from bridge.agent import BridgeAgent, as_list  # noqa: E402
from bridge.config import BridgeConfig  # noqa: E402
from bridge.mock_llm import MockLLMClient  # noqa: E402
from bridge.rcon import RconAuthError, RconClient, RconError  # noqa: E402


DEFAULT_FACTORIO_BIN = (
    Path.home() / ".local/share/Steam/steamapps/common/Factorio/bin/x64/factorio"
)
PASS_SENTINEL = "[AI_COMPANION_TEST] ALL_TESTS_PASSED"
RCON_HOST = "127.0.0.1"
RCON_PORT = 27115
RCON_PASSWORD = "testpass"
GAME_PORT = 34297


def pick_free_port(sock_type: int, preferred: int) -> int:
    """Bind preferred localhost port if available, else ask OS for an ephemeral free port."""
    for candidate in (preferred, 0):
        with socket.socket(socket.AF_INET, sock_type) as sock:
            try:
                sock.bind((RCON_HOST, candidate))
                return int(sock.getsockname()[1])
            except OSError:
                if candidate == 0:
                    raise
    raise TestFailure(f"Unable to allocate free port near {preferred}")


class TestFailure(RuntimeError):
    """Raised when a test step or assertion fails."""


def resolve_factorio_bin(cli_path: str | None) -> Path:
    candidate = Path(
        cli_path or os.environ.get("FACTORIO_BIN") or DEFAULT_FACTORIO_BIN
    ).expanduser()
    if not candidate.exists():
        raise TestFailure(f"Factorio binary not found: {candidate}")
    return candidate


def setup_test_env(repo_root: Path, factorio_bin: Path) -> dict[str, Path]:
    test_env = repo_root / ".test-env"
    write_data = test_env / "write-data"
    mods_dir = test_env / "mods"
    write_data.mkdir(parents=True, exist_ok=True)
    mods_dir.mkdir(parents=True, exist_ok=True)

    factorio_root = factorio_bin.resolve().parent.parent.parent
    read_data = factorio_root / "data"
    if not (read_data / "base").is_dir():
        raise TestFailure(f"Factorio read-data directory missing base/: {read_data}")

    config_ini = test_env / "config.ini"
    cp = configparser.ConfigParser()
    cp["path"] = {
        "read-data": str(read_data),
        "write-data": str(write_data),
    }
    with config_ini.open("w", encoding="utf-8") as fh:
        cp.write(fh, space_around_delimiters=False)

    mod_link = mods_dir / "ai-companion"
    target_mod = repo_root / "mod"
    if mod_link.is_symlink():
        if mod_link.resolve() != target_mod.resolve():
            mod_link.unlink()
            mod_link.symlink_to(target_mod)
    elif mod_link.exists():
        if mod_link.is_dir():
            shutil.rmtree(mod_link)
        else:
            mod_link.unlink()
        mod_link.symlink_to(target_mod)
    else:
        mod_link.symlink_to(target_mod)

    mod_list = {
        "mods": [
            {"name": "base", "enabled": True},
            {"name": "space-age", "enabled": False},
            {"name": "quality", "enabled": False},
            {"name": "elevated-rails", "enabled": False},
            {"name": "recycler", "enabled": False},
            {"name": "ai-companion", "enabled": True},
        ]
    }
    mod_list_path = mods_dir / "mod-list.json"
    mod_list_path.write_text(json.dumps(mod_list, indent=2) + "\n", encoding="utf-8")

    server_settings = {
        "name": "AI Companion Test Server",
        "description": "Isolated headless test server",
        "tags": ["test"],
        "max_players": 4,
        "visibility": {"public": False, "lan": False},
        "username": "",
        "password": "",
        "token": "",
        "game_password": "",
        "require_user_verification": False,
        "max_upload_in_kilobytes_per_second": 0,
        "max_upload_slots": 5,
        "minimum_latency_in_ticks": 0,
        "max_heartbeats_per_second": 60,
        "ignore_player_limit_for_returning_players": False,
        "allow_commands": "true",
        "autosave_interval": 0,
        "autosave_slots": 1,
        "afk_autokick_interval": 0,
        "auto_pause": False,
        "auto_pause_when_players_connect": False,
        "only_admins_can_pause_the_game": False,
        "autosave_only_on_server": True,
        "non_blocking_saving": False,
    }
    server_settings_path = test_env / "server-settings.json"
    server_settings_path.write_text(
        json.dumps(server_settings, indent=2) + "\n", encoding="utf-8"
    )

    return {
        "test_env": test_env,
        "write_data": write_data,
        "mods_dir": mods_dir,
        "config_ini": config_ini,
        "server_settings": server_settings_path,
        "test_save": test_env / "test-save.zip",
    }


def run_factorio_cmd(
    factorio_bin: Path,
    paths: dict[str, Path],
    extra_args: list[str],
    timeout: float = 120.0,
) -> subprocess.CompletedProcess[str]:
    cmd = [
        str(factorio_bin),
        "-c",
        str(paths["config_ini"]),
        "--mod-directory",
        str(paths["mods_dir"]),
        *extra_args,
    ]
    return subprocess.run(
        cmd,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


def assert_no_critical_errors(log_text: str, step_name: str) -> None:
    forbidden_markers = [
        "Script error",
        "Error ModManager",
        "Error Util",
        "Error MainLoop",
        "Warning Prototype",
        "not accessed",
        "LuaException",
    ]
    for line in log_text.splitlines():
        if "Finished checking unused prototype data" in line:
            continue
        low = line.lower()
        for marker in forbidden_markers:
            if marker.lower() in low:
                raise TestFailure(f"{step_name}: error/warning in log: {line}")


def step_dump_data(factorio_bin: Path, paths: dict[str, Path]) -> None:
    print("\n=== Step 1: Prototype & Syntax Validation (--dump-data) ===")
    dump_file = paths["write_data"] / "script-output" / "data-raw-dump.json"
    if dump_file.exists():
        dump_file.unlink()

    proc = run_factorio_cmd(
        factorio_bin,
        paths,
        ["--check-unused-prototype-data", "--dump-data"],
        timeout=120.0,
    )
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode != 0:
        raise TestFailure(
            f"Step 1 failed with exit code {proc.returncode}:\n{combined}"
        )

    assert_no_critical_errors(combined, "Step 1")

    if "ai-companion" not in combined:
        raise TestFailure(f"Step 1: ai-companion not mentioned in Factorio output:\n{combined}")

    if not dump_file.is_file():
        raise TestFailure(f"Step 1: missing expected dump file: {dump_file}")

    with dump_file.open("r", encoding="utf-8") as fh:
        dump_data = json.load(fh)
    if "character" not in dump_data or "car" not in dump_data:
        raise TestFailure("Step 1: data-raw-dump.json missing core base prototypes")

    print(
        f"PASS Step 1: exit=0, dump size={dump_file.stat().st_size} bytes, "
        "no unused prototype warnings."
    )


def step_test_scenario(factorio_bin: Path, paths: dict[str, Path]) -> None:
    print("\n=== Step 2: Automated In-Game Lua Tests (--test-scenario) ===")
    proc = run_factorio_cmd(
        factorio_bin,
        paths,
        ["--test-scenario", "ai-companion/test-suite", "--test-ticks", "15600"],
        timeout=120.0,
    )
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode != 0:
        raise TestFailure(
            f"Step 2 failed with exit code {proc.returncode}:\n{combined}"
        )

    assert_no_critical_errors(combined, "Step 2")

    if PASS_SENTINEL not in combined:
        raise TestFailure(
            f"Step 2: {PASS_SENTINEL!r} sentinel missing from scenario output "
            f"(possible test timeout or early exit):\n{combined}"
        )

    print("PASS Step 2: ai-companion/test-suite passed with ALL_TESTS_PASSED.")


class ManagedFactorioServer:
    """Context manager guaranteeing clean Factorio server startup and termination."""

    def __init__(
        self,
        factorio_bin: Path,
        paths: dict[str, Path],
        log_path: Path,
        save_path: Path | None = None,
        rcon_port: int = RCON_PORT,
        rcon_password: str = RCON_PASSWORD,
        game_port: int = GAME_PORT,
    ) -> None:
        self.factorio_bin = factorio_bin
        self.paths = paths
        self.log_path = log_path
        self.save_path = save_path or paths["test_save"]
        self.rcon_port = rcon_port
        self.rcon_password = rcon_password
        self.game_port = game_port
        self.proc: subprocess.Popen[str] | None = None
        self._log_fh: Any = None
        self.exit_code: int | None = None

    def __enter__(self) -> ManagedFactorioServer:
        if self.log_path.exists():
            self.log_path.unlink()
        self._log_fh = self.log_path.open("w", encoding="utf-8")
        cmd = [
            str(self.factorio_bin),
            "-c",
            str(self.paths["config_ini"]),
            "--mod-directory",
            str(self.paths["mods_dir"]),
            "--start-server",
            str(self.save_path),
            "--port",
            str(self.game_port),
            "--rcon-port",
            str(self.rcon_port),
            "--rcon-password",
            self.rcon_password,
            "--server-settings",
            str(self.paths["server_settings"]),
        ]
        self.proc = subprocess.Popen(
            cmd,
            cwd=str(REPO_ROOT),
            stdout=self._log_fh,
            stderr=subprocess.STDOUT,
            text=True,
        )
        self._wait_for_rcon()
        return self

    def _wait_for_rcon(self, timeout: float = 30.0) -> None:
        deadline = time.monotonic() + timeout
        last_err: Exception | None = None
        while time.monotonic() < deadline:
            if self.proc is not None and self.proc.poll() is not None:
                log_text = self.read_log()
                raise TestFailure(
                    f"Factorio server exited early with code {self.proc.returncode}:\n{log_text}"
                )
            try:
                with RconClient(RCON_HOST, self.rcon_port, self.rcon_password, timeout=2.0) as client:
                    res = client.execute_json("ai_cmd", {"action": "ping"})
                    if res.get("ok") is True:
                        return
            except (OSError, RconError, RconAuthError) as exc:
                last_err = exc
            time.sleep(0.25)

        raise TestFailure(f"Timed out waiting for RCON readiness: {last_err}\n{self.read_log()}")

    def read_log(self) -> str:
        if self.log_path.exists():
            return self.log_path.read_text(encoding="utf-8", errors="replace")
        return ""

    def wait_for_log_text(self, needle: str, timeout: float = 10.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if needle in self.read_log():
                return True
            time.sleep(0.1)
        return False

    def stop(self) -> int | None:
        if self.proc is None:
            return self.exit_code
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.exit_code = self.proc.wait(timeout=10.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.exit_code = self.proc.wait(timeout=5.0)
        else:
            self.exit_code = self.proc.returncode
        self.proc = None
        if self._log_fh is not None:
            self._log_fh.close()
            self._log_fh = None
        return self.exit_code

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.stop()


def create_fresh_save(
    factorio_bin: Path,
    paths: dict[str, Path],
    save_path: Path | None = None,
) -> Path:
    target = save_path or paths["test_save"]
    if target.exists():
        target.unlink()
    proc = run_factorio_cmd(
        factorio_bin,
        paths,
        ["--create", str(target), "--map-gen-seed", "42"],
        timeout=60.0,
    )
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode != 0 or not target.is_file():
        raise TestFailure(f"Failed to create test save:\n{combined}")
    return target


def assert_cond(cond: bool, msg: str) -> None:
    if not cond:
        raise TestFailure(msg)


def step_rcon_integration(factorio_bin: Path, paths: dict[str, Path]) -> None:
    print("\n=== Step 3: Headless RCON Integration + Save/Reload Test ===")
    create_fresh_save(factorio_bin, paths)
    rcon_port = pick_free_port(socket.SOCK_STREAM, RCON_PORT)
    game_port = pick_free_port(socket.SOCK_DGRAM, GAME_PORT)

    log1 = paths["test_env"] / "server_run_1.log"
    log2 = paths["test_env"] / "server_run_2.log"

    saved_pos: dict[str, float] = {}

    with ManagedFactorioServer(
        factorio_bin, paths, log1, rcon_port=rcon_port, game_port=game_port
    ) as server:
        with RconClient(RCON_HOST, rcon_port, RCON_PASSWORD, timeout=5.0) as client:
            initial = client.execute_json("ai_list_bots")
            assert_cond(initial.get("ok") is True, f"ai_list_bots failed: {initial}")
            initial_bots = initial.get("bots")
            assert_cond(
                initial_bots == [] or initial_bots == {},
                f"expected empty bots initially, got {initial_bots!r}",
            )

            spawn = client.execute_json(
                "ai_spawn", {"name": "Ada", "role": "engineer", "mode": "autonomous"}
            )
            assert_cond(spawn.get("ok") is True, f"ai_spawn failed: {spawn}")
            assert_cond(spawn.get("bot_id") == "ada", f"unexpected bot_id: {spawn}")

            st1 = client.execute_json("ai_get_state", {"bot_id": "ada"})
            assert_cond(st1.get("ok") is True, f"ai_get_state failed: {st1}")
            assert_cond(st1.get("valid") is True, f"bot not valid: {st1}")
            assert_cond(st1.get("mode") == "autonomous", f"unexpected mode: {st1}")
            pos = st1.get("position")
            assert_cond(
                isinstance(pos, dict)
                and isinstance(pos.get("x"), (int, float))
                and isinstance(pos.get("y"), (int, float)),
                f"invalid position in state: {st1}",
            )
            saved_pos = {"x": float(pos["x"]), "y": float(pos["y"])}

            say_res = client.execute_json(
                "ai_say", {"bot_id": "ada", "message": "Milestone 1 ready!"}
            )
            assert_cond(say_res.get("ok") is True, f"ai_say failed: {say_res}")

            mode_res = client.execute_json(
                "ai_set_mode", {"bot_id": "ada", "mode": "manual"}
            )
            assert_cond(mode_res.get("ok") is True, f"ai_set_mode failed: {mode_res}")

            st2 = client.execute_json("ai_get_state", {"bot_id": "ada"})
            assert_cond(st2.get("mode") == "manual", f"mode not updated to manual: {st2}")

            bad_raw = client.execute("/ai_cmd {not valid").strip()
            bad_json = json.loads(bad_raw)
            assert_cond(
                bad_json.get("ok") is False and bad_json.get("error") == "invalid_json",
                f"expected invalid_json error, got {bad_json}",
            )

            # Reset Ada to autonomous and spawn Bob in manual mode for bridge --mock-llm tests
            assert_cond(
                client.execute_json("ai_set_mode", {"bot_id": "ada", "mode": "autonomous"}).get("ok") is True,
                "failed to reset mode to autonomous",
            )
            spawn_bob = client.execute_json(
                "ai_spawn",
                {
                    "name": "Bob",
                    "role": "miner",
                    "mode": "manual",
                    "position": {"x": saved_pos["x"] - 4.0, "y": saved_pos["y"]},
                },
            )
            assert_cond(spawn_bob.get("ok") is True, f"ai_spawn Bob failed: {spawn_bob}")

            # Grant Ada 20 iron-plate via silent-command (first call confirms Factorio's achievement warning)
            ada_unit = int(st1["unit_number"])
            give_lua = (
                "local s = game.surfaces['nauvis']; "
                "for _, e in ipairs(s.find_entities_filtered{name='character'}) do "
                f"if e.valid and e.unit_number == {ada_unit} then "
                "e.insert{name='iron-plate', count=20}; break end end"
            )
            client.execute("/silent-command -- confirm lua console")
            client.execute(f"/silent-command {give_lua}")
            st_inv = client.execute_json("ai_get_state", {"bot_id": "ada"})
            plate_count = sum(
                int(item.get("count", 0))
                for item in as_list(st_inv.get("inventory"))
                if item.get("name") == "iron-plate"
            )
            assert_cond(plate_count == 20, f"expected 20 iron-plate on Ada, got: {st_inv}")

            # Run Python BridgeAgent in --mock-llm mode: small talk ignored + @Ada come here
            bridge_cfg = BridgeConfig(
                rcon_host=RCON_HOST,
                rcon_port=rcon_port,
                rcon_password=RCON_PASSWORD,
                mock_llm=True,
                autonomous_interval=60.0,
            )
            agent = BridgeAgent(config=bridge_cfg, rcon=client, llm=MockLLMClient())

            sim_small = client.execute_json(
                "ai_simulate_chat",
                {
                    "player_name": "Alice",
                    "player_index": 1,
                    "position": {"x": saved_pos["x"] + 4.0, "y": saved_pos["y"] - 2.0},
                    "message": "Should we build more copper later?",
                },
            )
            assert_cond(sim_small.get("ok") is True, f"simulate_chat small talk failed: {sim_small}")

            alice_x = saved_pos["x"] + 6.0
            alice_y = saved_pos["y"]
            sim_move = client.execute_json(
                "ai_simulate_chat",
                {
                    "player_name": "Alice",
                    "player_index": 1,
                    "position": {"x": alice_x, "y": alice_y},
                    "message": "@Ada come here",
                },
            )
            assert_cond(sim_move.get("ok") is True, f"simulate_chat move failed: {sim_move}")

            step1 = agent.step()
            assert_cond(
                agent.stats["chat_ignored"] == 1 and step1["chat_handled"] == 1 and step1["autonomous_runs"] == 0,
                f"unexpected bridge step1 stats: {step1}, {agent.stats}",
            )

            deadline = time.monotonic() + 10.0
            st_after_move = client.execute_json("ai_get_state", {"bot_id": "ada"})
            while st_after_move.get("active_task") is not None and time.monotonic() < deadline:
                time.sleep(0.15)
                st_after_move = client.execute_json("ai_get_state", {"bot_id": "ada"})

            assert_cond(st_after_move.get("active_task") is None, f"@Ada come here timed out: {st_after_move}")
            assert_cond(st_after_move.get("last_order_by") == "Alice", f"expected last_order_by=Alice: {st_after_move}")
            mpos = st_after_move.get("position") or {}
            move_dist = ((float(mpos.get("x", 9999)) - alice_x) ** 2 + (float(mpos.get("y", 9999)) - alice_y) ** 2) ** 0.5
            assert_cond(move_dist <= 1.5, f"Ada did not reach Alice ({alice_x}, {alice_y}): {mpos}")

            bob_state = client.execute_json("ai_get_state", {"bot_id": "bob"})
            assert_cond(bob_state.get("last_order_by") is None, f"Bob should not be ordered: {bob_state}")

            # Addressed craft order: Ada craft 2 iron-gear-wheel
            sim_craft = client.execute_json(
                "ai_simulate_chat",
                {
                    "player_name": "Alice",
                    "player_index": 1,
                    "position": {"x": alice_x, "y": alice_y},
                    "message": "Ada craft 2 iron-gear-wheel",
                },
            )
            assert_cond(sim_craft.get("ok") is True, f"simulate_chat craft failed: {sim_craft}")
            step2 = agent.step()
            assert_cond(step2["chat_handled"] == 1, f"expected chat_handled=1 for craft: {step2}")

            deadline = time.monotonic() + 10.0
            st_after_craft = client.execute_json("ai_get_state", {"bot_id": "ada"})
            while st_after_craft.get("active_task") is not None and time.monotonic() < deadline:
                time.sleep(0.15)
                st_after_craft = client.execute_json("ai_get_state", {"bot_id": "ada"})

            assert_cond(st_after_craft.get("active_task") is None, f"craft timed out: {st_after_craft}")
            inv_map = {
                item.get("name"): int(item.get("count", 0))
                for item in as_list(st_after_craft.get("inventory"))
            }
            assert_cond(
                inv_map.get("iron-gear-wheel", 0) >= 2 and inv_map.get("iron-plate", 0) == 16,
                f"expected >=2 gears and 16 plates, got inventory={inv_map}",
            )

            # Milestone 4: ai_get_factory_summary + build_module via chat + autonomous planning cycle
            fsum = client.execute_json("ai_get_factory_summary", {"bot_id": "ada"})
            assert_cond(fsum.get("ok") is True, f"ai_get_factory_summary failed: {fsum}")
            assert_cond(
                isinstance(fsum.get("power"), dict)
                and isinstance(fsum.get("nearest_resources"), dict)
                and isinstance(fsum.get("entity_counts"), dict),
                f"incomplete factory summary: {fsum}",
            )

            # Grant Ada materials for smelting_column count=1
            give_mod_lua = (
                "local s = game.surfaces['nauvis']; "
                "for _, e in ipairs(s.find_entities_filtered{name='character'}) do "
                f"if e.valid and e.unit_number == {ada_unit} then "
                "e.insert{name='stone-furnace', count=1}; "
                "e.insert{name='inserter', count=2}; "
                "e.insert{name='transport-belt', count=4}; "
                "e.insert{name='small-electric-pole', count=2}; "
                "break end end"
            )
            client.execute(f"/silent-command {give_mod_lua}")

            sim_build = client.execute_json(
                "ai_simulate_chat",
                {
                    "player_name": "Alice",
                    "player_index": 1,
                    "position": {"x": alice_x, "y": alice_y},
                    "message": "@Ada build module smelting_column 1",
                },
            )
            assert_cond(sim_build.get("ok") is True, f"simulate_chat build failed: {sim_build}")
            step3 = agent.step()
            assert_cond(step3["chat_handled"] == 1, f"expected chat_handled=1 for build_module: {step3}")

            deadline = time.monotonic() + 15.0
            st_after_build = client.execute_json("ai_get_state", {"bot_id": "ada"})
            while st_after_build.get("active_task") is not None and time.monotonic() < deadline:
                time.sleep(0.2)
                st_after_build = client.execute_json("ai_get_state", {"bot_id": "ada"})

            assert_cond(st_after_build.get("active_task") is None, f"build_module timed out: {st_after_build}")
            last_build = st_after_build.get("last_task_result") or {}
            assert_cond(
                last_build.get("status") == "completed" and last_build.get("type") == "build_module",
                f"build_module failed: {st_after_build}",
            )
            fsum2 = client.execute_json("ai_get_factory_summary", {"bot_id": "ada"})
            assert_cond(
                int((fsum2.get("entity_counts") or {}).get("stone-furnace", 0)) >= 1,
                f"expected >=1 stone-furnace after build_module, got: {fsum2}",
            )

            # Trigger event-driven planning cycle from completed build_module + verify persistent plan
            from bridge.ollama import ToolCall

            seen_event_prompts: list[str] = []

            def _record_event_plan(prompt: str) -> ToolCall:
                seen_event_prompts.append(prompt)
                return ToolCall(
                    "set_plan",
                    {
                        "goal": "Smelting expanded",
                        "steps": ["Build furnaces", "Check coal"],
                    },
                )

            assert isinstance(agent.llm, MockLLMClient)
            agent.llm.event_action = _record_event_plan
            agent.last_autonomous_run["ada"] = 0.0
            step_auto = agent.step()
            agent.llm.event_action = None
            assert_cond(
                step_auto["chat_handled"] == 0
                and step_auto["autonomous_runs"] == 1
                and step_auto["event_replans"] == 1,
                f"expected 1 event-triggered autonomous run, got: {step_auto}",
            )
            assert_cond(
                len(seen_event_prompts) == 1 and "[EVENT]" in seen_event_prompts[0],
                f"expected [EVENT] prompt after build_module completion: {seen_event_prompts}",
            )
            ada_mem = agent.memory.get_or_create("ada", "Ada")
            assert_cond(
                ada_mem.plan is not None and ada_mem.plan.goal == "Smelting expanded",
                f"expected persisted BotMemory plan on Ada, got: {ada_mem.plan}",
            )

            # Milestone 5: Multi-bot item transfer & @all stop via --mock-llm chat
            assert_cond(
                client.execute_json("ai_set_mode", {"bot_id": "bob", "mode": "autonomous"}).get("ok") is True,
                "failed to set bob autonomous",
            )
            sim_transfer = client.execute_json(
                "ai_simulate_chat",
                {
                    "player_name": "Alice",
                    "player_index": 1,
                    "position": {"x": alice_x, "y": alice_y},
                    "message": "@Ada transfer 4 iron-plate to bob",
                },
            )
            assert_cond(sim_transfer.get("ok") is True, f"simulate_chat transfer failed: {sim_transfer}")
            step_tr = agent.step()
            assert_cond(step_tr["chat_handled"] == 1, f"expected chat_handled=1 for transfer: {step_tr}")

            deadline = time.monotonic() + 10.0
            st_after_tr = client.execute_json("ai_get_state", {"bot_id": "ada"})
            while st_after_tr.get("active_task") is not None and time.monotonic() < deadline:
                time.sleep(0.15)
                st_after_tr = client.execute_json("ai_get_state", {"bot_id": "ada"})
            assert_cond(st_after_tr.get("active_task") is None, f"transfer timed out: {st_after_tr}")

            bob_after_tr = client.execute_json("ai_get_state", {"bot_id": "bob"})
            bob_plates = sum(
                int(it.get("count", 0))
                for it in as_list(bob_after_tr.get("inventory"))
                if it.get("name") == "iron-plate"
            )
            ada_plates = sum(
                int(it.get("count", 0))
                for it in as_list(st_after_tr.get("inventory"))
                if it.get("name") == "iron-plate"
            )
            assert_cond(
                bob_plates == 4 and ada_plates == 12,
                f"expected bob=4, ada=12 iron-plate after transfer, got bob={bob_plates}, ada={ada_plates}",
            )

            # Grant Ada combat gear and verify ai_equip_gear + @Ada switch to pistol + @Ada defend via RCON
            grant_gear_lua = (
                "local s = game.surfaces['nauvis']; "
                "for _, e in ipairs(s.find_entities_filtered{name='character'}) do "
                f"if e.valid and e.unit_number == {ada_unit} then "
                "e.insert{name='pistol', count=1}; "
                "e.insert{name='submachine-gun', count=1}; "
                "e.insert{name='firearm-magazine', count=10}; "
                "break end end"
            )
            client.execute(f"/silent-command {grant_gear_lua}")
            eq_rcon = client.execute_json("ai_equip_gear", {"bot_id": "ada"})
            assert_cond(
                eq_rcon.get("ok") is True and eq_rcon.get("weapon") == "submachine-gun",
                f"ai_equip_gear failed over RCON: {eq_rcon}",
            )
            scan_rcon = client.execute_json("ai_scan_nearby_items", {"bot_id": "ada", "category": "all"})
            assert_cond(scan_rcon.get("ok") is True and isinstance(scan_rcon.get("totals"), dict), f"ai_scan_nearby_items failed: {scan_rcon}")
            bom_rcon = client.execute_json("ai_analyze_bom", {"bot_id": "ada", "items": {"stone-furnace": 2}})
            assert_cond(
                bom_rcon.get("ok") is True and (bom_rcon.get("missing_direct") or {}).get("stone-furnace") == 2,
                f"ai_analyze_bom failed: {bom_rcon}",
            )
            team_rcon = client.execute_json("ai_get_team_status")
            assert_cond(team_rcon.get("ok") is True and isinstance(team_rcon.get("bots"), list), f"ai_get_team_status failed: {team_rcon}")
            reqs_rcon = client.execute_json("ai_list_requests")
            assert_cond(reqs_rcon.get("ok") is True, f"ai_list_requests failed: {reqs_rcon}")

            sim_switch = client.execute_json(
                "ai_simulate_chat",
                {
                    "player_name": "Alice",
                    "player_index": 1,
                    "position": {"x": alice_x, "y": alice_y},
                    "message": "@Ada switch to pistol",
                },
            )
            assert_cond(sim_switch.get("ok") is True, f"simulate_chat switch failed: {sim_switch}")
            step_switch = agent.step()
            assert_cond(step_switch["chat_handled"] == 1, f"expected chat_handled=1 for weapon switch: {step_switch}")
            assert_cond(
                (client.execute_json("ai_get_state", {"bot_id": "ada"}).get("combat") or {}).get("weapon") == "pistol",
                "expected @Ada switch to pistol to switch active weapon to pistol",
            )

            sim_defend = client.execute_json(
                "ai_simulate_chat",
                {
                    "player_name": "Alice",
                    "player_index": 1,
                    "position": {"x": alice_x, "y": alice_y},
                    "message": "@Ada defend the area",
                },
            )
            assert_cond(sim_defend.get("ok") is True, f"simulate_chat defend failed: {sim_defend}")
            step_def = agent.step()
            assert_cond(step_def["chat_handled"] == 1, f"expected chat_handled=1 for defend: {step_def}")
            st_def = client.execute_json("ai_get_state", {"bot_id": "ada"})
            assert_cond(
                (st_def.get("active_task") or {}).get("type") == "defend_area",
                f"expected active defend_area task on Ada, got: {st_def}",
            )

            sim_stop_all = client.execute_json(
                "ai_simulate_chat",
                {
                    "player_name": "Alice",
                    "player_index": 1,
                    "position": {"x": alice_x, "y": alice_y},
                    "message": "@all stop",
                },
            )
            assert_cond(sim_stop_all.get("ok") is True, f"simulate_chat @all stop failed: {sim_stop_all}")
            step_stop = agent.step()
            assert_cond(step_stop["chat_handled"] == 2, f"expected 2 bots stopped via @all, got: {step_stop}")
            assert_cond(
                client.execute_json("ai_get_state", {"bot_id": "ada"}).get("mode") == "stopped"
                and client.execute_json("ai_get_state", {"bot_id": "bob"}).get("mode") == "stopped",
                "expected both ada and bob to be stopped after @all stop",
            )
            assert_cond(
                client.execute_json("ai_set_mode", {"bot_id": "ada", "mode": "autonomous"}).get("ok") is True,
                "failed to re-enable ada before save/reload",
            )
            # Verify overhead status + plan summary & clean spawn/despawn over RCON
            st_set = client.execute_json(
                "ai_set_status",
                {"bot_id": "ada", "status": "Thinking...", "kind": "thinking", "plan": "Smelt iron (1/2)"},
            )
            assert_cond(
                st_set.get("ok") is True and st_set.get("status_text") == "Thinking...",
                f"ai_set_status failed: {st_set}",
            )
            st_chk = client.execute_json("ai_get_state", {"bot_id": "ada"})
            assert_cond(
                st_chk.get("status_text") == "Thinking..." and st_chk.get("plan_summary") == "Smelt iron (1/2)",
                f"expected status_text/plan_summary in ai_get_state: {st_chk}",
            )
            assert_cond(
                client.execute_json("ai_set_status", {"bot_id": "ada", "status": ""}).get("status_text") == "Idle",
                "clearing ai_set_status should revert status_text to Idle",
            )
            sp_nova = client.execute_json("ai_spawn", {"name": "Nova", "role": "defender"})
            assert_cond(sp_nova.get("ok") is True, f"ai_spawn Nova failed: {sp_nova}")
            dsp_nova = client.execute_json("ai_despawn", {"bot_id": "nova"})
            assert_cond(dsp_nova.get("ok") is True and dsp_nova.get("despawned") is True, f"ai_despawn Nova failed: {dsp_nova}")

            # Verify Stage 2 landmarks + research/maintenance summary fields over RCON
            lm_set = client.execute_json("ai_set_landmark", {"bot_id": "ada", "landmark_name": "armory", "x": 12.0, "y": -4.0, "kind": "armory"})
            assert_cond(lm_set.get("ok") is True, f"ai_set_landmark failed: {lm_set}")
            lm_list = client.execute_json("ai_list_landmarks", {"bot_id": "ada"})
            assert_cond(
                lm_list.get("ok") is True and any(m.get("id") == "armory" for m in as_list(lm_list.get("landmarks"))),
                f"ai_list_landmarks missing armory: {lm_list}",
            )
            assert_cond(
                client.execute_json("ai_delete_landmark", {"landmark_name": "armory"}).get("ok") is True,
                "ai_delete_landmark armory failed",
            )
            fsum_v12 = client.execute_json("ai_get_factory_summary", {"bot_id": "ada"})
            assert_cond(
                isinstance(fsum_v12.get("research"), dict) and isinstance(fsum_v12.get("maintenance"), dict),
                f"expected research and maintenance in ai_get_factory_summary: {fsum_v12}",
            )
            agent.close()

            # CLI subprocess smoke check: python3 -m bridge --mock-llm --max-cycles 2
            cli_proc = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "bridge",
                    "--mock-llm",
                    "--host",
                    RCON_HOST,
                    "--port",
                    str(rcon_port),
                    "--password",
                    RCON_PASSWORD,
                    "--max-cycles",
                    "2",
                    "--poll-interval",
                    "0.1",
                ],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                timeout=15.0,
                check=False,
            )
            assert_cond(
                cli_proc.returncode == 0,
                f"bridge CLI exited with {cli_proc.returncode}:\n{cli_proc.stdout}\n{cli_proc.stderr}",
            )

            # Start a mid-task move_to across /server-save and verify completion after reload
            target_x = saved_pos["x"] + 18.0
            target_y = saved_pos["y"]
            mv_res = client.execute_json(
                "ai_move_to",
                {"bot_id": "ada", "x": target_x, "y": target_y, "radius": 0.9, "issued_by": "Alice"},
            )
            assert_cond(mv_res.get("ok") is True, f"ai_move_to failed: {mv_res}")

            st_moving = client.execute_json("ai_get_state", {"bot_id": "ada"})
            active_task = st_moving.get("active_task")
            assert_cond(
                isinstance(active_task, dict) and active_task.get("type") == "move_to",
                f"expected active move_to task before save, got: {st_moving}",
            )

            save_out = client.execute("/server-save")
            print(f"RCON /server-save response: {save_out.strip()!r}")
            saved_ok = server.wait_for_log_text("Saving finished", timeout=10.0)
            assert_cond(
                saved_ok,
                f"Server did not log 'Saving finished' after /server-save:\n{server.read_log()}",
            )

        rc1 = server.stop()
        assert_cond(rc1 == 0, f"First server exited with non-zero code {rc1}")

    assert_no_critical_errors(log1.read_text(encoding="utf-8", errors="replace"), "Step 3 (run 1)")

    # Restart server from the saved file and verify persistence + mid-task completion
    rcon_port_reload = pick_free_port(socket.SOCK_STREAM, rcon_port)
    game_port_reload = pick_free_port(socket.SOCK_DGRAM, game_port)
    with ManagedFactorioServer(
        factorio_bin, paths, log2, rcon_port=rcon_port_reload, game_port=game_port_reload
    ) as server2:
        with RconClient(RCON_HOST, rcon_port_reload, RCON_PASSWORD, timeout=5.0) as client2:
            st_reloaded = client2.execute_json("ai_get_state", {"bot_id": "ada"})
            assert_cond(st_reloaded.get("ok") is True, f"reloaded get_state failed: {st_reloaded}")
            assert_cond(st_reloaded.get("valid") is True, f"reloaded bot invalid: {st_reloaded}")
            assert_cond(
                st_reloaded.get("mode") == "autonomous",
                f"reloaded mode mismatch: {st_reloaded}",
            )
            assert_cond(
                st_reloaded.get("last_order_by") == "Alice",
                f"reloaded last_order_by mismatch: {st_reloaded}",
            )

            deadline = time.monotonic() + 10.0
            final_state = st_reloaded
            while final_state.get("active_task") is not None and time.monotonic() < deadline:
                time.sleep(0.2)
                final_state = client2.execute_json("ai_get_state", {"bot_id": "ada"})

            assert_cond(
                final_state.get("active_task") is None,
                f"reloaded move_to task did not finish in time: {final_state}",
            )
            last_res = final_state.get("last_task_result") or {}
            assert_cond(
                last_res.get("status") == "completed" and last_res.get("type") == "move_to",
                f"reloaded move_to failed: {final_state}",
            )
            fpos = final_state.get("position") or {}
            dist_to_goal = ((float(fpos.get("x", 9999)) - target_x) ** 2 + (float(fpos.get("y", 9999)) - target_y) ** 2) ** 0.5
            assert_cond(
                dist_to_goal <= 1.5,
                f"reloaded bot did not arrive at ({target_x}, {target_y}): got {fpos} (dist={dist_to_goal:.2f})",
            )
        rc2 = server2.stop()
        assert_cond(rc2 == 0, f"Second server exited with non-zero code {rc2}")

    assert_no_critical_errors(log2.read_text(encoding="utf-8", errors="replace"), "Step 3 (run 2)")
    print("PASS Step 3: Bridge --mock-llm chat/tools, CLI subprocess, and mid-task Save/Reload verified.")


def step_benchmark(factorio_bin: Path, paths: dict[str, Path]) -> None:
    print("\n=== Step 4: Stability & UPS Benchmark (4 active bots, --benchmark) ===")
    bench_save = paths["test_env"] / "benchmark-save.zip"
    create_fresh_save(factorio_bin, paths, save_path=bench_save)
    bench_log = paths["test_env"] / "benchmark_setup.log"
    rcon_port = pick_free_port(socket.SOCK_STREAM, RCON_PORT)
    game_port = pick_free_port(socket.SOCK_DGRAM, GAME_PORT)

    with ManagedFactorioServer(
        factorio_bin, paths, bench_log, save_path=bench_save, rcon_port=rcon_port, game_port=game_port
    ) as server:
        with RconClient(RCON_HOST, rcon_port, RCON_PASSWORD, timeout=5.0) as client:
            spawns = [
                {"name": "Ada", "role": "builder", "position": {"x": 0.0, "y": -4.0}},
                {"name": "Bob", "role": "miner", "position": {"x": -4.0, "y": 0.0}},
                {"name": "Cara", "role": "logistics", "position": {"x": 4.0, "y": 0.0}},
                {"name": "Dan", "role": "engineer", "position": {"x": 0.0, "y": 10.0}},
            ]
            units: dict[str, int] = {}
            for sp in spawns:
                res = client.execute_json("ai_spawn", sp)
                assert_cond(res.get("ok") is True, f"benchmark spawn {sp['name']} failed: {res}")
                units[res["bot_id"]] = int(res["bot"]["unit_number"])

            client.execute("/silent-command -- confirm lua console")
            grant_lua = (
                "local s = game.surfaces['nauvis']; "
                "for _, e in ipairs(s.find_entities_filtered{name='character'}) do "
                f"if e.valid and e.unit_number == {units['cara']} then "
                "e.insert{name='iron-plate', count=40}; "
                f"elseif e.valid and e.unit_number == {units['dan']} then "
                "e.insert{name='stone-furnace', count=2}; "
                "e.insert{name='inserter', count=4}; "
                "e.insert{name='transport-belt', count=8}; "
                "e.insert{name='small-electric-pole', count=2}; "
                "end end"
            )
            client.execute(f"/silent-command {grant_lua}")

            assert_cond(
                client.execute_json("ai_move_to", {"bot_id": "ada", "x": 40.0, "y": 0.0}).get("ok") is True,
                "benchmark ada move_to failed",
            )
            assert_cond(
                client.execute_json("ai_move_to", {"bot_id": "bob", "x": -40.0, "y": 0.0}).get("ok") is True,
                "benchmark bob move_to failed",
            )
            assert_cond(
                client.execute_json("ai_craft_item", {"bot_id": "cara", "recipe_name": "iron-gear-wheel", "count": 15}).get("ok") is True,
                "benchmark cara craft_item failed",
            )
            assert_cond(
                client.execute_json("ai_move_to", {"bot_id": "cara", "x": 0.0, "y": 20.0, "queue": True}).get("ok") is True,
                "benchmark cara queued move_to failed",
            )
            dan_build = client.execute_json(
                "ai_build_module",
                {"bot_id": "dan", "module_type": "smelting_column", "anchor": "near_bot", "count": 2},
            )
            assert_cond(dan_build.get("ok") is True, f"benchmark dan build_module failed: {dan_build}")

            client.execute("/server-save")
            assert_cond(
                server.wait_for_log_text("Saving finished", timeout=10.0),
                f"Benchmark setup save did not finish:\n{server.read_log()}",
            )
        rc = server.stop()
        assert_cond(rc == 0, f"Benchmark setup server exited with code {rc}")

    assert_no_critical_errors(bench_log.read_text(encoding="utf-8", errors="replace"), "Step 4 (setup)")

    proc = run_factorio_cmd(
        factorio_bin,
        paths,
        [
            "--benchmark",
            str(bench_save),
            "--benchmark-ticks",
            "1000",
            "--disable-audio",
        ],
        timeout=120.0,
    )
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode != 0:
        raise TestFailure(f"Step 4 failed with exit code {proc.returncode}:\n{combined}")
    assert_no_critical_errors(combined, "Step 4")

    perf_lines = [
        line.strip()
        for line in combined.splitlines()
        if "Performed" in line or "avg:" in line
    ]
    for line in perf_lines:
        print(f"Benchmark: {line}")

    m_avg = re.search(r"avg:\s*([0-9.]+)\s*ms", combined)
    assert_cond(m_avg is not None, f"Could not parse avg ms from benchmark output:\n{combined}")
    avg_ms = float(m_avg.group(1))
    ups = 1000.0 / avg_ms if avg_ms > 0 else 99999.0
    assert_cond(avg_ms < 16.6, f"Benchmark exceeded 16.6 ms/tick (60 UPS budget): avg={avg_ms:.3f} ms")
    print(f"PASS Step 4: 1000-tick 4-bot benchmark avg={avg_ms:.3f} ms/tick (~{ups:.1f} UPS).")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Run Factorio 2.1 AI Companion headless tests.")
    parser.add_argument(
        "--factorio-bin",
        default=None,
        help="Path to factorio binary (default: Steam installation path or $FACTORIO_BIN).",
    )
    parser.add_argument(
        "--steps",
        default="1,2,3",
        help="Comma-separated steps to run from {1,2,3,4} (default: 1,2,3).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv or sys.argv[1:])
    raw_steps = [s.strip() for s in args.steps.split(",") if s.strip()]
    valid_steps = {"1", "2", "3", "4"}
    for s in raw_steps:
        if s not in valid_steps:
            print(f"ERROR: invalid step {s!r}; expected subset of 1,2,3,4", file=sys.stderr)
            return 2

    try:
        factorio_bin = resolve_factorio_bin(args.factorio_bin)
        paths = setup_test_env(REPO_ROOT, factorio_bin)

        if "1" in raw_steps:
            step_dump_data(factorio_bin, paths)
        if "2" in raw_steps:
            step_test_scenario(factorio_bin, paths)
        if "3" in raw_steps:
            step_rcon_integration(factorio_bin, paths)
        if "4" in raw_steps:
            step_benchmark(factorio_bin, paths)
    except TestFailure as exc:
        print(f"\nTEST FAILURE: {exc}", file=sys.stderr)
        return 1

    print("\nALL REQUESTED TEST STEPS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
