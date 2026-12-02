"""Prioritized AI bridge event loop connecting Factorio RCON with Ollama / Mock LLM."""

from __future__ import annotations

import json
import logging
import threading
import time
from typing import Any, Callable

from bridge.config import BridgeConfig
from bridge.memory import BotMemoryManager
from bridge.ollama import ChatBackend, OllamaError
from bridge.rcon import RconClient, RconError
from bridge.tools import TOOL_DEFINITIONS, execute_tool_call


logger = logging.getLogger("bridge.agent")


def as_list(val: Any) -> list[Any]:
    """Normalize Factorio JSON arrays (which serialize empty Lua tables as {})."""
    return val if isinstance(val, list) else []


def format_task_result_compact(last_res: dict[str, Any] | None) -> str:
    """Render a compact summary of a bot's last task result including missing items or counts."""
    if not isinstance(last_res, dict):
        return "none"
    t = last_res.get("type") or "?"
    st = last_res.get("status") or "?"
    extra: list[str] = []
    reason = last_res.get("reason")
    if reason:
        extra.append(str(reason))
    details = last_res.get("details")
    if isinstance(details, dict):
        missing = details.get("missing_items")
        if isinstance(missing, dict) and missing:
            m_parts = [f"{k}={missing[k]}" for k in sorted(missing.keys())]
            extra.append(",".join(m_parts))
        elif "collected" in details and details.get("item"):
            req = details.get("requested", details.get("collected"))
            extra.append(f"collected={details.get('item')}:{details.get('collected')}/{req}")
        elif "refueled" in details:
            extra.append(f"refueled={details['refueled']}")
        elif "mined" in details and details.get("item"):
            extra.append(f"mined={details.get('item')}x{details.get('mined')}")
        elif "delivered" in details and details.get("item"):
            extra.append(
                f"delivered={details.get('item')}x{details.get('delivered')}->{details.get('requester', '?')}"
            )
        elif "built" in details:
            extra.append(f"built={details['built']}")
            if int(details.get("supply_steps") or 0) > 0:
                extra.append(f"supply_steps={details['supply_steps']}")
        elif "kills" in details:
            extra.append(f"kills={details['kills']}")
    if extra:
        return f"{t}:{st}({';'.join(extra)})"
    return f"{t}:{st}"


def format_requests_compact(req_res: dict[str, Any] | None) -> str:
    """Render open/claimed team requests concisely for multi-bot LLM prompts."""
    if not isinstance(req_res, dict) or not req_res.get("ok"):
        return "none"
    reqs = [r for r in as_list(req_res.get("requests")) if isinstance(r, dict)]
    if not reqs:
        return "none"
    parts: list[str] = []
    for r in reqs[:8]:
        rem = r.get("remaining", r.get("count", "?"))
        claimed = f"->{r['claimed_by']}" if r.get("claimed_by") else ""
        parts.append(
            f"#{r.get('id', '?')} {r.get('status', '?')}{claimed} {r.get('priority', 'normal')} "
            f"{r.get('requester_bot_id', '?')}: {r.get('item', '?')} x{rem}"
        )
    return "; ".join(parts)


def format_bot_state_compact(state: dict[str, Any]) -> str:
    """Render a compact one-line summary of bot state for LLM context."""
    pos = state.get("position")
    pos_str = f"({pos['x']},{pos['y']})" if isinstance(pos, dict) and "x" in pos else "none"
    veh = state.get("vehicle")
    veh_str = f"{veh.get('name')}:{veh.get('seat')}" if isinstance(veh, dict) else "none"
    task = state.get("active_task")
    task_str = task.get("type") if isinstance(task, dict) else "idle"
    last_str = format_task_result_compact(state.get("last_task_result"))
    inv = [
        f"{item.get('name')}={item.get('count')}"
        for item in as_list(state.get("inventory"))[:12]
        if isinstance(item, dict)
    ]
    inv_str = ",".join(inv) if inv else "empty"
    combat = state.get("combat") if isinstance(state.get("combat"), dict) else {}
    hp = state.get("health")
    max_hp = combat.get("max_health")
    hp_str = f" hp={hp}/{max_hp or hp}" if hp is not None else ""
    weapon = combat.get("weapon")
    ammo_count = combat.get("ammo_count") or 0
    gun_str = f" gun={weapon}({ammo_count})" if weapon else " gun=none"
    armor = combat.get("armor")
    armor_str = f" armor={armor}" if armor else ""
    return (
        f"mode={state.get('mode', '?')} valid={state.get('valid', False)} "
        f"pos={pos_str}{hp_str}{gun_str}{armor_str} vehicle={veh_str} task={task_str} "
        f"queue={state.get('task_queue_length', 0)} last={last_str} inv=[{inv_str}]"
    )


def format_factory_summary_compact(summary: dict[str, Any]) -> str:
    """Render a compact one-line overview of factory power, production, resources, and buildings."""
    if not summary.get("ok"):
        return "unavailable"
    power = summary.get("power") or {}
    power_str = (
        f"{power.get('production_kw', 0)}/{power.get('consumption_kw', 0)}kW"
        f"(sat={power.get('satisfaction', 0)})"
    )
    prod_items = []
    for entry in as_list(summary.get("production"))[:6]:
        if isinstance(entry, dict):
            prod_items.append(
                f"{entry.get('name')}:+{entry.get('produced_per_min', 0)}/-{entry.get('consumed_per_min', 0)}"
            )
    prod_str = ",".join(prod_items) if prod_items else "none"
    res_map = summary.get("nearest_resources")
    res_items = []
    if isinstance(res_map, dict):
        for rname in sorted(res_map.keys()):
            rinfo = res_map[rname]
            if isinstance(rinfo, dict):
                res_items.append(f"{rname}@{rinfo.get('distance', '?')}m")
    res_str = ",".join(res_items) if res_items else "none"
    water = summary.get("nearest_water")
    water_str = f"{water.get('distance', '?')}m" if isinstance(water, dict) else "none"
    counts_map = summary.get("entity_counts")
    cnt_items = []
    if isinstance(counts_map, dict):
        for k in sorted(counts_map.keys()):
            v = int(counts_map[k] or 0)
            if v > 0:
                cnt_items.append(f"{k}={v}")
    cnt_str = ",".join(cnt_items) if cnt_items else "none"
    return f"power={power_str} prod=[{prod_str}] res=[{res_str}] water={water_str} ents=[{cnt_str}]"


class BridgeAgent:
    """Orchestrates RCON polling, chat priority handling, tool calls, and autonomous turns."""

    def __init__(
        self,
        config: BridgeConfig,
        rcon: RconClient,
        llm: ChatBackend,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.config = config
        self.rcon = rcon
        self.llm = llm
        self.clock = clock
        self.memory = BotMemoryManager(max_messages=config.max_history_messages)
        self.last_chat_id = 0
        self.last_autonomous_run: dict[str, float] = {}
        self.last_event_replan: dict[str, float] = {}
        self._seen_task_result_keys: dict[str, tuple[Any, Any]] = {}
        self.stats: dict[str, int] = {
            "chat_handled": 0,
            "chat_ignored": 0,
            "tool_calls": 0,
            "autonomous_runs": 0,
            "event_replans": 0,
            "errors": 0,
        }

    def sync_bots(self) -> dict[str, dict[str, Any]]:
        """Fetch current bot summaries keyed by bot_id."""
        res = self.rcon.execute_json("ai_list_bots")
        if not res.get("ok"):
            raise RconError(f"ai_list_bots failed: {res}")
        bots: dict[str, dict[str, Any]] = {}
        for entry in as_list(res.get("bots")):
            if isinstance(entry, dict) and entry.get("bot_id"):
                bots[str(entry["bot_id"])] = entry
        return bots

    def ensure_spawned_bots(self, bots: dict[str, dict[str, Any]]) -> dict[str, dict[str, Any]]:
        """Spawn any configured startup bots that do not currently exist as valid bots."""
        changed = False
        for spec in self.config.spawn_bots:
            raw = spec.strip()
            if not raw:
                continue
            if ":" in raw:
                name, role = raw.split(":", 1)
            else:
                name, role = raw, "general"
            name = name.strip()
            role = role.strip() or "general"
            bot_id = name.lower()
            existing = bots.get(bot_id)
            if existing and existing.get("valid") is True:
                continue
            res = self.rcon.execute_json(
                "ai_spawn",
                {"name": name, "role": role, "mode": "autonomous"},
            )
            if res.get("ok"):
                changed = True
            else:
                logger.warning("Failed to spawn startup bot %s: %s", name, res)
        return self.sync_bots() if changed else bots

    def _run_llm_turn(
        self,
        bot_id: str,
        bot_info: dict[str, Any],
        user_prompt: str,
        issued_by: str | None = None,
        max_rounds: int = 4,
        *,
        think: bool | None = None,
        num_predict: int | None = None,
    ) -> str:
        mem = self.memory.get_or_create(
            bot_id=bot_id,
            bot_name=str(bot_info.get("name") or bot_id),
            role=str(bot_info.get("role") or "general"),
        )
        mem.append({"role": "user", "content": user_prompt})

        for _ in range(max_rounds):
            resp = self.llm.chat(mem.messages(), TOOL_DEFINITIONS, think=think, num_predict=num_predict)
            if resp.thinking:
                logger.debug("Bot %s reasoning: %s", bot_id, resp.thinking[:400])
            if resp.tool_calls:
                mem.append(
                    {
                        "role": "assistant",
                        "content": resp.content or "",
                        "tool_calls": [
                            {"function": {"name": tc.name, "arguments": tc.arguments}}
                            for tc in resp.tool_calls
                        ],
                    }
                )
                for tc in resp.tool_calls:
                    tool_res = execute_tool_call(
                        self.rcon,
                        bot_id,
                        tc,
                        issued_by=issued_by,
                        bot_memory=mem,
                    )
                    self.stats["tool_calls"] += 1
                    mem.append(
                        {
                            "role": "tool",
                            "name": tc.name,
                            "content": json.dumps(tool_res, ensure_ascii=False, sort_keys=True),
                        }
                    )
                continue

            if resp.content:
                mem.append({"role": "assistant", "content": resp.content})
                self.rcon.execute_json(
                    "ai_say",
                    {"bot_id": bot_id, "message": resp.content[:350]},
                )
            return resp.content

        return ""

    @staticmethod
    def _build_chat_prompt(msg: dict[str, Any], state: dict[str, Any], plan_compact: str = "none") -> str:
        pos = msg.get("position")
        if isinstance(pos, dict) and "x" in pos and "y" in pos:
            pos_str = f"({pos['x']}, {pos['y']})"
        else:
            pos_str = "unknown"
        plan_line = f"Plan: {plan_compact}\n" if plan_compact and plan_compact != "none" else ""
        return (
            f"Sender: {msg.get('player_name', 'Spelare')} (index={msg.get('player_index', 0)})\n"
            f"SenderPos: {pos_str}\n"
            f"BotState: {format_bot_state_compact(state)}\n"
            f"{plan_line}"
            f"Message: {msg.get('message', '')}"
        )

    def poll_and_handle_chat(self, bots: dict[str, dict[str, Any]]) -> int:
        """Poll player chat queue and handle only messages addressing known bots."""
        res = self.rcon.execute_json("ai_poll_chat", {"since_id": self.last_chat_id})
        if not res.get("ok"):
            raise RconError(f"ai_poll_chat failed: {res}")

        latest_id = int(res.get("latest_id") or 0)
        if latest_id > self.last_chat_id:
            self.last_chat_id = latest_id

        handled = 0
        for msg in as_list(res.get("messages")):
            if not isinstance(msg, dict):
                continue
            msg_id = int(msg.get("id") or 0)
            if msg_id > self.last_chat_id:
                self.last_chat_id = msg_id

            addressed = [b for b in as_list(msg.get("addressed_bots")) if b in bots]
            if not addressed:
                self.stats["chat_ignored"] += 1
                continue

            for bot_id in addressed:
                bot_info = bots[bot_id]
                state = self.rcon.execute_json("ai_get_state", {"bot_id": bot_id})
                mem = self.memory.get_or_create(
                    bot_id=bot_id,
                    bot_name=str(bot_info.get("name") or bot_id),
                    role=str(bot_info.get("role") or "general"),
                )
                prompt = self._build_chat_prompt(msg, state, plan_compact=mem.format_plan_compact())
                try:
                    self._run_llm_turn(
                        bot_id=bot_id,
                        bot_info=bot_info,
                        user_prompt=prompt,
                        issued_by=str(msg.get("player_name") or "") or None,
                        max_rounds=4,
                        think=self.config.effective_chat_think,
                        num_predict=None,
                    )
                    handled += 1
                    self.stats["chat_handled"] += 1
                except OllamaError as exc:
                    self.stats["errors"] += 1
                    logger.warning("Ollama error handling chat for %s: %s", bot_id, exc)
        return handled

    @staticmethod
    def _task_result_key(last_res: Any) -> tuple[Any, Any] | None:
        if not isinstance(last_res, dict):
            return None
        status = last_res.get("status")
        if status not in ("completed", "completed_partial", "failed"):
            return None
        return (last_res.get("task_id"), last_res.get("tick"))

    def sync_task_cursors(self, bots: dict[str, dict[str, Any]]) -> None:
        """Record existing last_task_result entries on startup so bridge skips stale history."""
        for bot_id, bot_info in bots.items():
            key = self._task_result_key(bot_info.get("last_task_result"))
            if key is not None:
                self._seen_task_result_keys[bot_id] = key

    def maybe_run_autonomous_planning(self, bots: dict[str, dict[str, Any]]) -> tuple[int, int]:
        """Run event-driven replanning or periodic autonomous planning for idle autonomous bots."""
        now = self.clock()
        scheduled: list[tuple[str, str, dict[str, Any] | None]] = []

        for bot_id in sorted(bots.keys()):
            bot_info = bots[bot_id]
            if bot_info.get("valid") is not True:
                continue
            if bot_info.get("mode") != "autonomous":
                continue
            if bot_info.get("active_task") is not None:
                continue
            if int(bot_info.get("task_queue_length") or 0) > 0:
                continue

            last_res = bot_info.get("last_task_result")
            res_key = self._task_result_key(last_res)
            if res_key is not None and res_key != self._seen_task_result_keys.get(bot_id):
                self._seen_task_result_keys[bot_id] = res_key
                if now - self.last_event_replan.get(bot_id, -1e9) >= self.config.event_replan_cooldown:
                    scheduled.append((bot_id, "event", last_res))
                    continue

            last_run = self.last_autonomous_run.get(bot_id, -1e9)
            if now - last_run >= self.config.autonomous_interval:
                scheduled.append((bot_id, "autonomous", None))

        if not scheduled:
            return 0, 0

        summary_compact = "unavailable"
        try:
            summary = self.rcon.execute_json("ai_get_factory_summary", {"bot_id": scheduled[0][0]})
            summary_compact = format_factory_summary_compact(summary)
        except (RconError, OSError) as exc:
            logger.warning("Failed to fetch factory summary: %s", exc)

        requests_compact: str | None = None
        if len(bots) >= 2:
            try:
                req_res = self.rcon.execute_json("ai_list_requests", {"status": "active"})
                requests_compact = format_requests_compact(req_res)
            except (RconError, OSError) as exc:
                logger.warning("Failed to fetch team requests: %s", exc)

        runs = 0
        event_replans = 0
        auto_num_predict = self.config.ollama_autonomous_num_predict or None

        for bot_id, trigger_kind, last_res in scheduled:
            bot_info = bots[bot_id]
            self.last_autonomous_run[bot_id] = now
            if trigger_kind == "event":
                self.last_event_replan[bot_id] = now

            state = self.rcon.execute_json("ai_get_state", {"bot_id": bot_id})
            mem = self.memory.get_or_create(
                bot_id=bot_id,
                bot_name=str(bot_info.get("name") or bot_id),
                role=str(bot_info.get("role") or "general"),
            )
            plan_compact = mem.format_plan_compact()
            req_line = f"TeamRequests: {requests_compact}\n" if requests_compact is not None else ""

            if trigger_kind == "event" and isinstance(last_res, dict):
                prompt = (
                    f"[EVENT] TaskEvent: {format_task_result_compact(last_res)}\n"
                    f"BotState: {format_bot_state_compact(state)}\n"
                    f"Plan: {plan_compact}\n"
                    f"{req_line}"
                    f"FactorySummary: {summary_compact}\n"
                    "Update your Plan if needed and start the next concrete step, or leave empty to stay idle."
                )
            else:
                prompt = (
                    f"[AUTONOMOUS] BotState: {format_bot_state_compact(state)}\n"
                    f"Plan: {plan_compact}\n"
                    f"{req_line}"
                    f"FactorySummary: {summary_compact}\n"
                    "Decide one constructive next action (and maintain Plan via set_plan/update_plan_step if multi-step) or reply empty to stay idle."
                )

            try:
                self._run_llm_turn(
                    bot_id=bot_id,
                    bot_info=bot_info,
                    user_prompt=prompt,
                    issued_by=None,
                    max_rounds=6,
                    think=self.config.ollama_autonomous_think,
                    num_predict=auto_num_predict,
                )
                runs += 1
                self.stats["autonomous_runs"] += 1
                if trigger_kind == "event":
                    event_replans += 1
                    self.stats["event_replans"] += 1
            except OllamaError as exc:
                self.stats["errors"] += 1
                logger.warning("Ollama error during %s turn for %s: %s", trigger_kind, bot_id, exc)

        return runs, event_replans

    def step(self) -> dict[str, int]:
        """Execute one prioritized bridge iteration (chat strictly preempts autonomous/event)."""
        bots = self.sync_bots()
        chat_handled = self.poll_and_handle_chat(bots)
        auto_runs = 0
        event_replans = 0
        if chat_handled == 0:
            auto_runs, event_replans = self.maybe_run_autonomous_planning(bots)
        return {
            "bots": len(bots),
            "chat_handled": chat_handled,
            "autonomous_runs": auto_runs,
            "event_replans": event_replans,
        }

    def sync_chat_cursor(self) -> None:
        """Advance last_chat_id to the server's latest message so startup skips stale history."""
        res = self.rcon.execute_json("ai_poll_chat", {"since_id": 0})
        if res.get("ok"):
            latest_id = int(res.get("latest_id") or 0)
            if latest_id > self.last_chat_id:
                self.last_chat_id = latest_id

    def run(
        self,
        max_cycles: int | None = None,
        stop_event: threading.Event | None = None,
    ) -> None:
        """Continuously poll RCON and dispatch LLM turns until stopped or max_cycles reached."""
        bots = self.sync_bots()
        if self.config.spawn_bots:
            bots = self.ensure_spawned_bots(bots)
        self.sync_task_cursors(bots)
        try:
            self.sync_chat_cursor()
        except (RconError, OSError) as exc:
            logger.warning("Initial chat cursor sync error (will retry): %s", exc)

        cycles = 0
        while not (stop_event and stop_event.is_set()):
            try:
                self.step()
            except (RconError, OSError) as exc:
                self.stats["errors"] += 1
                logger.warning("RCON cycle error (will retry): %s", exc)

            cycles += 1
            if max_cycles is not None and cycles >= max_cycles:
                break

            if stop_event is not None:
                stop_event.wait(self.config.poll_interval)
            else:
                time.sleep(self.config.poll_interval)
