"""Prioritized AI bridge event loop connecting Factorio RCON with Ollama / Mock LLM."""

from __future__ import annotations

from concurrent.futures import Future, ThreadPoolExecutor
import json
import logging
import threading
import time
from typing import Any, Callable

from bridge.config import BridgeConfig
from bridge.fast_path import match_fast_path
from bridge.memory import BotMemory, BotMemoryManager
from bridge.ollama import ChatBackend, OllamaError
from bridge.rcon import RconClient, RconError
from bridge.tools import TOOL_DEFINITIONS, execute_tool_call, select_tools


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
        elif "repaired" in details or "rebuilt" in details:
            extra.append(f"repaired={details.get('repaired', 0)},rebuilt={details.get('rebuilt', 0)}")
        elif "turrets_built" in details or "ammo_loaded" in details:
            extra.append(f"turrets={details.get('turrets_built', 0)},ammo={details.get('ammo_loaded', 0)}")
        elif "packs_loaded" in details:
            extra.append(f"packs_loaded={details.get('packs_loaded', 0)}")
        elif "dumped" in details or "burned_wood" in details:
            extra.append(f"dumped={details.get('dumped', 0)},burned_wood={details.get('burned_wood', 0)}")
        elif "upgraded" in details:
            extra.append(f"upgraded={details.get('upgraded', 0)}")
        elif "loops" in details:
            extra.append(f"loops={details.get('loops', 0)},repaired={details.get('repaired', 0)}")
        elif "items_recovered" in details:
            extra.append(f"recovered={details.get('items_recovered', 0)}")
        elif "kills" in details:
            extra.append(f"kills={details['kills']}")
    if extra:
        return f"{t}:{st}({';'.join(extra)})"
    return f"{t}:{st}"


def format_landmarks_compact(lm_res: dict[str, Any] | None) -> str | None:
    """Render saved landmarks concisely, or None if none exist."""
    if not isinstance(lm_res, dict) or not lm_res.get("ok"):
        return None
    lms = [m for m in as_list(lm_res.get("landmarks")) if isinstance(m, dict)]
    if not lms:
        return None
    parts: list[str] = []
    for m in lms[:8]:
        pos = m.get("position") or {}
        if "x" in pos and "y" in pos:
            parts.append(f"{m.get('name', '?')}@({pos['x']},{pos['y']})")
        else:
            parts.append(str(m.get("name", "?")))
    return ", ".join(parts)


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
    free_slots = state.get("inventory_free_slots")
    total_slots = state.get("inventory_total_slots")
    slots_str = (
        f" free_slots={int(free_slots)}/{int(total_slots or '?')}"
        if isinstance(free_slots, (int, float)) and free_slots <= 12
        else ""
    )
    corpse_str = ""
    if state.get("has_corpse"):
        cpos = state.get("corpse_position")
        if isinstance(cpos, dict) and "x" in cpos and "y" in cpos:
            corpse_str = f" corpse=({cpos['x']},{cpos['y']})"
        else:
            corpse_str = " corpse=yes"
    return (
        f"mode={state.get('mode', '?')} valid={state.get('valid', False)} "
        f"pos={pos_str}{hp_str}{gun_str}{armor_str}{slots_str}{corpse_str} vehicle={veh_str} task={task_str} "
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
    base = f"power={power_str} prod=[{prod_str}] res=[{res_str}] water={water_str} ents=[{cnt_str}]"

    res_info = summary.get("research")
    if isinstance(res_info, dict):
        cur = res_info.get("current")
        if isinstance(cur, dict) and cur.get("name"):
            tech_str = f"{cur.get('name')}({cur.get('progress', 0)}%)"
        else:
            tech_str = "none"
        labs = int(res_info.get("labs") or 0)
        avail = [str(a) for a in as_list(res_info.get("available"))[:3]]
        avail_str = f" avail=[{','.join(avail)}]" if avail and tech_str == "none" else ""
        base += f" tech={tech_str} labs={labs}{avail_str}"

    maint = summary.get("maintenance")
    if isinstance(maint, dict):
        dmg = int(maint.get("damaged_count") or 0)
        lost = int(maint.get("destroyed_count") or 0)
        if dmg > 0 or lost > 0:
            base += f" maint=dmg:{dmg}/lost:{lost}"

    return base


def _format_plan_summary(mem: BotMemory) -> str:
    """Render a compact plan badge for the HUD (empty string when no plan active)."""
    if mem.plan is None:
        return ""
    total = len(mem.plan.steps)
    done = sum(1 for s in mem.plan.steps if s.status in ("done", "skipped"))
    return f"{mem.plan.goal} ({done}/{total})"


class BridgeAgent:
    """Orchestrates RCON polling, chat priority handling, tool calls, and autonomous turns."""

    def __init__(
        self,
        config: BridgeConfig,
        rcon: RconClient,
        llm: ChatBackend,
        clock: Callable[[], float] = time.monotonic,
        planner_llm: ChatBackend | None = None,
    ) -> None:
        self.config = config
        self.rcon = rcon
        self.llm = llm
        self.planner_llm = planner_llm
        self.clock = clock
        self.memory = BotMemoryManager(max_messages=config.max_history_messages)
        self.last_chat_id = 0
        self.last_autonomous_run: dict[str, float] = {}
        self.last_event_replan: dict[str, float] = {}
        self._last_callout: dict[str, float] = {}
        self._seen_task_result_keys: dict[str, tuple[Any, Any]] = {}
        self._state_lock = threading.RLock()
        self._bot_generation: dict[str, int] = {}
        self._in_flight: dict[str, Future[None]] = {}
        self._executor = ThreadPoolExecutor(
            max_workers=max(1, int(getattr(config, "max_workers", 4))),
            thread_name_prefix="ai-bot",
        )
        self.stats: dict[str, int] = {
            "chat_handled": 0,
            "chat_ignored": 0,
            "fast_path_handled": 0,
            "tool_calls": 0,
            "autonomous_runs": 0,
            "event_replans": 0,
            "callouts": 0,
            "errors": 0,
        }

    def close(self) -> None:
        """Wait for any in-flight worker turns and shut down the thread pool."""
        with self._state_lock:
            pending = list(self._in_flight.values())
        for fut in pending:
            try:
                fut.result()
            except Exception as exc:
                logger.debug("Worker future exited with error during close: %s", exc)
        self._reap_finished_futures()
        self._executor.shutdown(wait=True)

    def _bump_generation(self, bot_id: str) -> int:
        with self._state_lock:
            nxt = self._bot_generation.get(bot_id, 0) + 1
            self._bot_generation[bot_id] = nxt
            return nxt

    def _current_generation(self, bot_id: str) -> int:
        with self._state_lock:
            return self._bot_generation.get(bot_id, 0)

    def _reap_finished_futures(self) -> None:
        with self._state_lock:
            finished = [bid for bid, fut in self._in_flight.items() if fut.done()]
            for bid in finished:
                fut = self._in_flight.pop(bid)
                exc = fut.exception()
                if exc is not None:
                    self.stats["errors"] += 1
                    if isinstance(exc, OllamaError):
                        logger.warning("Async Ollama worker error for %s: %s", bid, exc)
                    else:
                        logger.warning("Async worker error for %s: %s", bid, exc)

    def _push_status(
        self,
        bot_id: str,
        status: str | None = None,
        *,
        kind: str = "",
        plan: str | None = None,
    ) -> None:
        payload: dict[str, Any] = {"bot_id": bot_id}
        if status is not None:
            payload["status"] = status
            if kind:
                payload["kind"] = kind
        if plan is not None:
            payload["plan"] = plan
        try:
            self.rcon.execute_json("ai_set_status", payload)
        except (RconError, OSError) as exc:
            logger.debug("ai_set_status failed for %s: %s", bot_id, exc)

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
        expected_gen: int | None = None,
        backend: ChatBackend | None = None,
        tools: list[dict[str, Any]] | None = None,
    ) -> str:
        active_llm = backend or self.llm
        active_tools = tools if tools is not None else TOOL_DEFINITIONS
        with self._state_lock:
            if expected_gen is not None and self._bot_generation.get(bot_id, 0) != expected_gen:
                return ""
            mem = self.memory.get_or_create(
                bot_id=bot_id,
                bot_name=str(bot_info.get("name") or bot_id),
                role=str(bot_info.get("role") or "general"),
            )
            mem.append({"role": "user", "content": user_prompt})
            plan_summary = _format_plan_summary(mem)

        self._push_status(bot_id, "Thinking...", kind="thinking", plan=plan_summary)
        try:
            for _ in range(max_rounds):
                with self._state_lock:
                    if expected_gen is not None and self._bot_generation.get(bot_id, 0) != expected_gen:
                        logger.debug("Preempting LLM turn before chat call for %s", bot_id)
                        return ""
                    messages_snapshot = mem.messages()

                resp = active_llm.chat(messages_snapshot, active_tools, think=think, num_predict=num_predict)
                if resp.thinking:
                    logger.debug("Bot %s reasoning: %s", bot_id, resp.thinking[:400])

                with self._state_lock:
                    if expected_gen is not None and self._bot_generation.get(bot_id, 0) != expected_gen:
                        logger.debug("Discarding stale LLM response for %s (preempted)", bot_id)
                        return ""

                if resp.tool_calls:
                    with self._state_lock:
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
                        with self._state_lock:
                            if expected_gen is not None and self._bot_generation.get(bot_id, 0) != expected_gen:
                                return ""
                            mem_arg = mem
                        tool_res = execute_tool_call(
                            self.rcon,
                            bot_id,
                            tc,
                            issued_by=issued_by,
                            bot_memory=mem_arg,
                        )
                        with self._state_lock:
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
                    with self._state_lock:
                        if expected_gen is not None and self._bot_generation.get(bot_id, 0) != expected_gen:
                            return ""
                        mem.append({"role": "assistant", "content": resp.content})
                    self.rcon.execute_json(
                        "ai_say",
                        {"bot_id": bot_id, "message": resp.content[:350]},
                    )
                return resp.content

            return ""
        finally:
            if expected_gen is None or self._current_generation(bot_id) == expected_gen:
                with self._state_lock:
                    final_plan = _format_plan_summary(mem)
                self._push_status(bot_id, "", plan=final_plan)

    def _run_fast_path_turn(
        self,
        bot_id: str,
        bot_info: dict[str, Any],
        prompt: str,
        raw_message: str,
        sender_name: str,
        sender_pos: dict[str, Any] | None,
        bot_names: list[str],
        ping_pos: dict[str, Any] | None = None,
    ) -> bool:
        fp = match_fast_path(
            raw_message,
            sender_name,
            sender_pos,
            bot_names=bot_names,
            ping_pos=ping_pos,
        )
        if fp is None:
            return False

        self._bump_generation(bot_id)
        with self._state_lock:
            mem = self.memory.get_or_create(
                bot_id=bot_id,
                bot_name=str(bot_info.get("name") or bot_id),
                role=str(bot_info.get("role") or "general"),
            )
            mem.append({"role": "user", "content": prompt})

        tool_res = execute_tool_call(
            self.rcon,
            bot_id,
            fp.tool_call,
            issued_by=sender_name or None,
            bot_memory=mem,
        )
        reply = fp.reply if tool_res.get("ok") else f"Could not execute ({tool_res.get('error', 'error')})."
        with self._state_lock:
            self.stats["tool_calls"] += 1
            self.stats["fast_path_handled"] += 1
            mem.append({"role": "assistant", "content": reply})
            plan_summary = _format_plan_summary(mem)

        self._push_status(bot_id, "", plan=plan_summary)
        self.rcon.execute_json("ai_say", {"bot_id": bot_id, "message": reply[:350]})
        return True

    def _build_situational_alert(
        self,
        bot_id: str,
        role: str,
        state: dict[str, Any],
        summary: dict[str, Any],
        trigger_kind: str,
        last_res: dict[str, Any] | None,
    ) -> str | None:
        now = self.clock()
        cooldown = float(getattr(self.config, "callout_cooldown", 120.0))
        if now - self._last_callout.get(bot_id, -1e9) < cooldown:
            return None

        norm_role = role.lower()
        alert: str | None = None

        combat = state.get("combat") if isinstance(state.get("combat"), dict) else {}
        hp = state.get("health")
        max_hp = combat.get("max_health")
        if (
            state.get("valid") is True
            and isinstance(hp, (int, float))
            and isinstance(max_hp, (int, float))
            and max_hp > 0
            and (hp / max_hp) < 0.65
        ):
            alert = f"Health is getting low ({hp:.0f}/{max_hp:.0f}); prioritize healing or pulling back."
        elif combat.get("in_combat") and int(combat.get("ammo_count") or 0) <= 0:
            alert = "Engaged in combat with 0 ammo remaining — request or fetch ammunition."
        elif state.get("has_corpse"):
            cpos = state.get("corpse_position")
            where = f"({cpos['x']}, {cpos['y']})" if isinstance(cpos, dict) and "x" in cpos else "last death site"
            alert = f"Character corpse with dropped equipment waits at {where} — call recover_corpse when safe."

        if alert is None:
            free_slots = state.get("inventory_free_slots")
            if isinstance(free_slots, (int, float)) and int(free_slots) <= 8:
                alert = (
                    f"Backpack nearly full ({int(free_slots)} free slots left) — consider calling dump_excess "
                    "(deposits into strictly unfiltered chests only)."
                )

        if alert is None and trigger_kind == "event" and isinstance(last_res, dict) and last_res.get("status") == "completed":
            t = last_res.get("type")
            details = last_res.get("details") if isinstance(last_res.get("details"), dict) else {}
            if t in ("build_module", "resume_ghosts") and int(details.get("built") or 0) >= 4:
                alert = f"Finished {t} cleanly ({details.get('built')} entities placed) — share a brief progress note if helpful."
            elif t == "fulfill_request" and details.get("item") and details.get("delivered"):
                alert = f"Completed team delivery of {details.get('item')} x{details.get('delivered')} to {details.get('requester', 'teammate')}."

        if alert is None and norm_role in ("builder", "engineer", "defender", "general") and isinstance(summary, dict) and summary.get("ok"):
            maint = summary.get("maintenance") if isinstance(summary.get("maintenance"), dict) else {}
            dmg = int(maint.get("damaged_count") or 0)
            lost = int(maint.get("destroyed_count") or 0)
            if dmg > 0 or lost > 0:
                alert = (
                    f"Base maintenance alert: {dmg} damaged and {lost} destroyed structure(s) nearby "
                    "— consider calling repair_and_rebuild."
                )

        if alert is None and norm_role in ("builder", "engineer", "general") and isinstance(summary, dict) and summary.get("ok"):
            pwr = summary.get("power") if isinstance(summary.get("power"), dict) else {}
            cons = float(pwr.get("consumption_kw") or 0)
            sat = float(pwr.get("satisfaction") if pwr.get("satisfaction") is not None else 1.0)
            if cons > 0 and sat < 0.8:
                pct = int(round(sat * 100))
                alert = f"Factory power satisfaction dropped to {pct}% ({pwr.get('production_kw', 0)}/{cons:.0f} kW) — consider expanding steam power and warning players."

        if alert is None and norm_role in ("builder", "engineer", "general") and isinstance(summary, dict) and summary.get("ok"):
            res_info = summary.get("research") if isinstance(summary.get("research"), dict) else {}
            labs = int(res_info.get("labs") or 0)
            avail = [str(a) for a in as_list(res_info.get("available"))[:3]]
            if labs > 0 and res_info.get("current") is None and avail:
                alert = (
                    f"Research is idle with {labs} lab(s) online (next options: {', '.join(avail)}); "
                    "consider set_research and supply_labs."
                )

        if alert is not None:
            self._last_callout[bot_id] = now
            with self._state_lock:
                self.stats["callouts"] += 1
        return alert

    @staticmethod
    def _build_chat_prompt(
        msg: dict[str, Any],
        state: dict[str, Any],
        plan_compact: str = "none",
        landmarks_compact: str | None = None,
    ) -> str:
        pos = msg.get("position")
        if isinstance(pos, dict) and "x" in pos and "y" in pos:
            pos_str = f"({pos['x']}, {pos['y']})"
        else:
            pos_str = "unknown"
        ping_line = ""
        ping_pos = msg.get("ping_position")
        if isinstance(ping_pos, dict) and "x" in ping_pos and "y" in ping_pos:
            ping_line = f"PingPos: ({ping_pos['x']}, {ping_pos['y']}) (inline map ping)\n"
        else:
            last_ping = msg.get("last_ping")
            if isinstance(last_ping, dict) and isinstance(last_ping.get("position"), dict):
                lp_pos = last_ping["position"]
                if "x" in lp_pos and "y" in lp_pos:
                    age_s = int(round(float(last_ping.get("age_ticks") or 0) / 60.0))
                    ping_line = f"LastPingPos: ({lp_pos['x']}, {lp_pos['y']}) ({age_s}s ago)\n"
        plan_line = f"Plan: {plan_compact}\n" if plan_compact and plan_compact != "none" else ""
        lm_line = f"Landmarks: {landmarks_compact}\n" if landmarks_compact else ""
        return (
            f"Sender: {msg.get('player_name', 'Player')} (index={msg.get('player_index', 0)})\n"
            f"SenderPos: {pos_str}\n"
            f"{ping_line}"
            f"BotState: {format_bot_state_compact(state)}\n"
            f"{plan_line}"
            f"{lm_line}"
            f"Message: {msg.get('message', '')}"
        )

    def poll_and_handle_chat(self, bots: dict[str, dict[str, Any]], *, asynchronous: bool = False) -> int:
        """Poll player chat queue and handle only messages addressing known bots."""
        res = self.rcon.execute_json("ai_poll_chat", {"since_id": self.last_chat_id})
        if not res.get("ok"):
            raise RconError(f"ai_poll_chat failed: {res}")

        latest_id = int(res.get("latest_id") or 0)
        if latest_id > self.last_chat_id:
            self.last_chat_id = latest_id

        bot_names = [str(b.get("name") or bid) for bid, b in bots.items()]
        landmarks_compact: str | None = None
        if any(b in bots for m in as_list(res.get("messages")) if isinstance(m, dict) for b in as_list(m.get("addressed_bots"))):
            try:
                landmarks_compact = format_landmarks_compact(self.rcon.execute_json("ai_list_landmarks"))
            except (RconError, OSError):
                landmarks_compact = None
        handled = 0
        for msg in as_list(res.get("messages")):
            if not isinstance(msg, dict):
                continue
            msg_id = int(msg.get("id") or 0)
            if msg_id > self.last_chat_id:
                self.last_chat_id = msg_id

            addressed = [b for b in as_list(msg.get("addressed_bots")) if b in bots]
            if not addressed:
                with self._state_lock:
                    self.stats["chat_ignored"] += 1
                continue

            raw_message = str(msg.get("message") or "")
            sender_name = str(msg.get("player_name") or "Player")
            sender_pos = msg.get("position") if isinstance(msg.get("position"), dict) else None
            ping_pos = msg.get("ping_position") if isinstance(msg.get("ping_position"), dict) else None

            for bot_id in addressed:
                bot_info = bots[bot_id]
                state = self.rcon.execute_json("ai_get_state", {"bot_id": bot_id})
                with self._state_lock:
                    mem = self.memory.get_or_create(
                        bot_id=bot_id,
                        bot_name=str(bot_info.get("name") or bot_id),
                        role=str(bot_info.get("role") or "general"),
                    )
                    plan_compact = mem.format_plan_compact()
                prompt = self._build_chat_prompt(
                    msg,
                    state,
                    plan_compact=plan_compact,
                    landmarks_compact=landmarks_compact,
                )

                if getattr(self.config, "fast_path_enabled", True) and self._run_fast_path_turn(
                    bot_id=bot_id,
                    bot_info=bot_info,
                    prompt=prompt,
                    raw_message=raw_message,
                    sender_name=sender_name,
                    sender_pos=sender_pos,
                    bot_names=bot_names,
                    ping_pos=ping_pos,
                ):
                    handled += 1
                    with self._state_lock:
                        self.stats["chat_handled"] += 1
                    continue

                gen = self._bump_generation(bot_id)
                issued_by = str(msg.get("player_name") or "") or None
                chat_tools = select_tools(
                    role=str(bot_info.get("role") or "general"),
                    user_text=f"{raw_message}\n{plan_compact}",
                    state=state,
                    has_team=(len(bots) >= 2),
                    enabled=getattr(self.config, "dynamic_tools_enabled", True),
                )
                if asynchronous:
                    def _chat_worker(
                        bid: str = bot_id,
                        binfo: dict[str, Any] = bot_info,
                        p_text: str = prompt,
                        iby: str | None = issued_by,
                        g: int = gen,
                        t_subset: list[dict[str, Any]] = chat_tools,
                    ) -> None:
                        try:
                            self._run_llm_turn(
                                bot_id=bid,
                                bot_info=binfo,
                                user_prompt=p_text,
                                issued_by=iby,
                                max_rounds=4,
                                think=self.config.effective_chat_think,
                                num_predict=None,
                                expected_gen=g,
                                backend=self.llm,
                                tools=t_subset,
                            )
                        except OllamaError as exc:
                            with self._state_lock:
                                self.stats["errors"] += 1
                            logger.warning("Ollama error handling async chat for %s: %s", bid, exc)

                    with self._state_lock:
                        self._in_flight[bot_id] = self._executor.submit(_chat_worker)
                    handled += 1
                    with self._state_lock:
                        self.stats["chat_handled"] += 1
                else:
                    try:
                        self._run_llm_turn(
                            bot_id=bot_id,
                            bot_info=bot_info,
                            user_prompt=prompt,
                            issued_by=issued_by,
                            max_rounds=4,
                            think=self.config.effective_chat_think,
                            num_predict=None,
                            expected_gen=gen,
                            backend=self.llm,
                            tools=chat_tools,
                        )
                        handled += 1
                        with self._state_lock:
                            self.stats["chat_handled"] += 1
                    except OllamaError as exc:
                        with self._state_lock:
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

    def maybe_run_autonomous_planning(
        self,
        bots: dict[str, dict[str, Any]],
        *,
        asynchronous: bool = False,
    ) -> tuple[int, int]:
        """Run event-driven replanning or periodic autonomous planning for idle autonomous bots."""
        now = self.clock()
        scheduled: list[tuple[str, str, dict[str, Any] | None]] = []

        for bot_id in sorted(bots.keys()):
            if asynchronous:
                with self._state_lock:
                    in_flight = self._in_flight.get(bot_id)
                    if in_flight is not None and not in_flight.done():
                        continue
            bot_info = bots[bot_id]
            if bot_info.get("valid") is not True:
                continue
            mode = bot_info.get("mode")
            if mode not in ("autonomous", "manual"):
                continue
            if bot_info.get("active_task") is not None:
                continue
            if int(bot_info.get("task_queue_length") or 0) > 0:
                continue

            if mode == "manual":
                with self._state_lock:
                    mem = self.memory.get_or_create(
                        bot_id=bot_id,
                        bot_name=str(bot_info.get("name") or bot_id),
                        role=str(bot_info.get("role") or "general"),
                    )
                    has_player_plan = mem.has_unfinished_player_plan()
                if not has_player_plan:
                    continue

            last_res = bot_info.get("last_task_result")
            res_key = self._task_result_key(last_res)
            if res_key is not None and res_key != self._seen_task_result_keys.get(bot_id):
                self._seen_task_result_keys[bot_id] = res_key
                if now - self.last_event_replan.get(bot_id, -1e9) >= self.config.event_replan_cooldown:
                    scheduled.append((bot_id, "event", last_res))
                    continue

            if mode == "autonomous":
                last_run = self.last_autonomous_run.get(bot_id, -1e9)
                if now - last_run >= self.config.autonomous_interval:
                    scheduled.append((bot_id, "autonomous", None))

        if not scheduled:
            return 0, 0

        summary: dict[str, Any] = {}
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

        landmarks_compact: str | None = None
        try:
            landmarks_compact = format_landmarks_compact(self.rcon.execute_json("ai_list_landmarks"))
        except (RconError, OSError):
            landmarks_compact = None

        runs = 0
        event_replans = 0
        auto_num_predict = self.config.ollama_autonomous_num_predict or None

        for bot_id, trigger_kind, last_res in scheduled:
            bot_info = bots[bot_id]
            self.last_autonomous_run[bot_id] = now
            if trigger_kind == "event":
                self.last_event_replan[bot_id] = now

            state = self.rcon.execute_json("ai_get_state", {"bot_id": bot_id})
            with self._state_lock:
                mem = self.memory.get_or_create(
                    bot_id=bot_id,
                    bot_name=str(bot_info.get("name") or bot_id),
                    role=str(bot_info.get("role") or "general"),
                )
                plan_compact = mem.format_plan_compact()
            req_line = f"TeamRequests: {requests_compact}\n" if requests_compact is not None else ""
            lm_line = f"Landmarks: {landmarks_compact}\n" if landmarks_compact else ""
            alert = self._build_situational_alert(
                bot_id=bot_id,
                role=str(bot_info.get("role") or "general"),
                state=state,
                summary=summary,
                trigger_kind=trigger_kind,
                last_res=last_res,
            )
            alert_line = f"SituationalAlert: {alert}\n" if alert else ""

            if trigger_kind == "event" and isinstance(last_res, dict):
                tail = (
                    "Manual mode: execute ONLY the next step of the player's Plan and call clear_plan when complete."
                    if bot_info.get("mode") == "manual"
                    else "Update your Plan if needed and start the next concrete step, or leave empty to stay idle."
                )
                prompt = (
                    f"[EVENT] TaskEvent: {format_task_result_compact(last_res)}\n"
                    f"BotState: {format_bot_state_compact(state)}\n"
                    f"Plan: {plan_compact}\n"
                    f"{req_line}"
                    f"{lm_line}"
                    f"{alert_line}"
                    f"FactorySummary: {summary_compact}\n"
                    f"{tail}"
                )
            else:
                prompt = (
                    f"[AUTONOMOUS] BotState: {format_bot_state_compact(state)}\n"
                    f"Plan: {plan_compact}\n"
                    f"{req_line}"
                    f"{lm_line}"
                    f"{alert_line}"
                    f"FactorySummary: {summary_compact}\n"
                    "Decide one constructive next action (and maintain Plan via set_plan/update_plan_step if multi-step) or reply empty to stay idle."
                )

            gen = self._current_generation(bot_id)
            signal_parts: list[str] = [plan_compact]
            if requests_compact and requests_compact != "none":
                signal_parts.append(f"TeamRequests: {requests_compact}")
            if landmarks_compact:
                signal_parts.append(f"Landmarks: {landmarks_compact}")
            if alert:
                signal_parts.append(alert)
            if isinstance(last_res, dict) and trigger_kind == "event":
                signal_parts.append(format_task_result_compact(last_res))
            if isinstance(summary, dict) and summary.get("ok"):
                maint = summary.get("maintenance") if isinstance(summary.get("maintenance"), dict) else {}
                if int(maint.get("damaged_count") or 0) > 0 or int(maint.get("destroyed_count") or 0) > 0:
                    signal_parts.append("maint=dmg:1")
                res_sum = summary.get("research") if isinstance(summary.get("research"), dict) else {}
                if int(res_sum.get("labs") or 0) > 0 and res_sum.get("current") is None:
                    signal_parts.append("research is idle")

            auto_tools = select_tools(
                role=str(bot_info.get("role") or "general"),
                user_text="\n".join(signal_parts),
                state=state,
                has_team=(len(bots) >= 2),
                enabled=getattr(self.config, "dynamic_tools_enabled", True),
            )
            planner_backend = self.planner_llm or self.llm

            if asynchronous:
                def _auto_worker(
                    bid: str = bot_id,
                    binfo: dict[str, Any] = bot_info,
                    p_text: str = prompt,
                    g: int = gen,
                    tkind: str = trigger_kind,
                    p_backend: ChatBackend = planner_backend,
                    t_subset: list[dict[str, Any]] = auto_tools,
                ) -> None:
                    try:
                        self._run_llm_turn(
                            bot_id=bid,
                            bot_info=binfo,
                            user_prompt=p_text,
                            issued_by=None,
                            max_rounds=6,
                            think=self.config.ollama_autonomous_think,
                            num_predict=auto_num_predict,
                            expected_gen=g,
                            backend=p_backend,
                            tools=t_subset,
                        )
                    except OllamaError as exc:
                        with self._state_lock:
                            self.stats["errors"] += 1
                        logger.warning("Ollama error during async %s turn for %s: %s", tkind, bid, exc)

                with self._state_lock:
                    self._in_flight[bot_id] = self._executor.submit(_auto_worker)
                    self.stats["autonomous_runs"] += 1
                    if trigger_kind == "event":
                        self.stats["event_replans"] += 1
                runs += 1
                if trigger_kind == "event":
                    event_replans += 1
            else:
                try:
                    self._run_llm_turn(
                        bot_id=bot_id,
                        bot_info=bot_info,
                        user_prompt=prompt,
                        issued_by=None,
                        max_rounds=6,
                        think=self.config.ollama_autonomous_think,
                        num_predict=auto_num_predict,
                        expected_gen=gen,
                        backend=planner_backend,
                        tools=auto_tools,
                    )
                    runs += 1
                    with self._state_lock:
                        self.stats["autonomous_runs"] += 1
                        if trigger_kind == "event":
                            self.stats["event_replans"] += 1
                    if trigger_kind == "event":
                        event_replans += 1
                except OllamaError as exc:
                    with self._state_lock:
                        self.stats["errors"] += 1
                    logger.warning("Ollama error during %s turn for %s: %s", trigger_kind, bot_id, exc)

        return runs, event_replans

    def step(self) -> dict[str, int]:
        """Execute one synchronous bridge iteration (chat strictly preempts autonomous/event)."""
        bots = self.sync_bots()
        chat_handled = self.poll_and_handle_chat(bots, asynchronous=False)
        auto_runs = 0
        event_replans = 0
        if chat_handled == 0:
            auto_runs, event_replans = self.maybe_run_autonomous_planning(bots, asynchronous=False)
        return {
            "bots": len(bots),
            "chat_handled": chat_handled,
            "autonomous_runs": auto_runs,
            "event_replans": event_replans,
        }

    def step_async(self) -> dict[str, int]:
        """Execute one non-blocking bridge iteration dispatching per-bot turns concurrently."""
        self._reap_finished_futures()
        bots = self.sync_bots()
        chat_handled = self.poll_and_handle_chat(bots, asynchronous=True)
        auto_runs = 0
        event_replans = 0
        if chat_handled == 0:
            auto_runs, event_replans = self.maybe_run_autonomous_planning(bots, asynchronous=True)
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
        """Continuously poll RCON and dispatch parallel per-bot turns until stopped."""
        bots = self.sync_bots()
        if self.config.spawn_bots:
            bots = self.ensure_spawned_bots(bots)
        self.sync_task_cursors(bots)
        try:
            self.sync_chat_cursor()
        except (RconError, OSError) as exc:
            logger.warning("Initial chat cursor sync error (will retry): %s", exc)

        cycles = 0
        try:
            while not (stop_event and stop_event.is_set()):
                try:
                    self.step_async()
                except (RconError, OSError) as exc:
                    with self._state_lock:
                        self.stats["errors"] += 1
                    logger.warning("RCON cycle error (will retry): %s", exc)

                cycles += 1
                if max_cycles is not None and cycles >= max_cycles:
                    break

                if stop_event is not None:
                    stop_event.wait(self.config.poll_interval)
                else:
                    time.sleep(self.config.poll_interval)
        finally:
            self.close()
