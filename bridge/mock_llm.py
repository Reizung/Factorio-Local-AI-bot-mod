"""Deterministic offline mock LLM backend for automated tests (--mock-llm)."""

from __future__ import annotations

import json
import re
from typing import Any, Callable

from bridge.ollama import ChatResponse, ToolCall


def _parse_sender_prompt(content: str) -> tuple[str, tuple[float, float] | None, str]:
    sender = "Player"
    sender_pos: tuple[float, float] | None = None
    message = content

    m_sender = re.search(r"^Sender:\s*(.+?)(?:\s*\(index=\d+\))?$", content, re.MULTILINE)
    if m_sender:
        sender = m_sender.group(1).strip()

    m_pos = re.search(
        r"^SenderPos:\s*\(\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*\)$",
        content,
        re.MULTILINE,
    )
    if m_pos:
        sender_pos = (float(m_pos.group(1)), float(m_pos.group(2)))

    m_msg = re.search(r"^Message:\s*(.+)$", content, re.MULTILINE | re.DOTALL)
    if m_msg:
        message = m_msg.group(1).strip()

    return sender, sender_pos, message


def _parse_ping_pos(content: str) -> tuple[float, float] | None:
    m = re.search(
        r"^(?:PingPos|LastPingPos):\s*\(\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*\)",
        content,
        re.MULTILINE,
    )
    if m:
        return (float(m.group(1)), float(m.group(2)))
    return None


def _parse_count_and_target(text: str, verbs: tuple[str, ...]) -> tuple[int, str] | None:
    verb_pat = "|".join(re.escape(v) for v in verbs)
    m1 = re.search(rf"\b(?:{verb_pat})\b\s+(\d+)\s+([a-zA-Z0-9_-]+)", text, re.IGNORECASE)
    if m1:
        return int(m1.group(1)), m1.group(2).lower()
    m2 = re.search(rf"\b(?:{verb_pat})\b\s+([a-zA-Z0-9_-]+)(?:\s+(\d+))?", text, re.IGNORECASE)
    if m2:
        cnt = int(m2.group(2)) if m2.group(2) else 1
        return cnt, m2.group(1).lower()
    return None


class MockLLMClient:
    """Offline rule-based chat backend implementing ChatBackend for integration testing."""

    def __init__(
        self,
        autonomous_action: Callable[[str], ToolCall | None] | None = None,
        event_action: Callable[[str], ToolCall | list[ToolCall] | None] | None = None,
    ) -> None:
        self.calls: list[dict[str, Any]] = []
        self.autonomous_action = autonomous_action
        self.event_action = event_action

    def chat(
        self,
        messages: list[dict[str, Any]],
        tools: list[dict[str, Any]],
        *,
        think: bool | None = None,
        num_predict: int | None = None,
    ) -> ChatResponse:
        self.calls.append(
            {
                "messages": list(messages),
                "tools_count": len(tools),
                "think": think,
                "num_predict": num_predict,
            }
        )
        if not messages:
            return ChatResponse(content="", tool_calls=[], raw={"mock": "empty"})

        last = messages[-1]
        if last.get("role") == "tool":
            return self._summarize_tool_results(messages)

        content = str(last.get("content") or "")
        if content.startswith("[EVENT]"):
            if self.event_action is not None:
                res = self.event_action(content)
                if isinstance(res, list) and res:
                    return ChatResponse(content="", tool_calls=res, raw={"mock": "event_action"})
                if isinstance(res, ToolCall):
                    return ChatResponse(content="", tool_calls=[res], raw={"mock": "event_action"})
            return ChatResponse(content="", tool_calls=[], raw={"mock": "event_idle"})

        if content.startswith("[AUTONOMOUS]"):
            if self.autonomous_action is not None:
                tc = self.autonomous_action(content)
                if tc is not None:
                    return ChatResponse(content="", tool_calls=[tc], raw={"mock": "autonomous_action"})
            return ChatResponse(content="", tool_calls=[], raw={"mock": "autonomous_idle"})

        sender, sender_pos, raw_msg = _parse_sender_prompt(content)
        ping_pos = _parse_ping_pos(content)
        msg = re.sub(r"\[gps=[^\]]+\]", " ", raw_msg, flags=re.IGNORECASE).strip()
        target_pos = ping_pos or sender_pos
        low = msg.lower()

        if re.search(r"\b(stop|stopp|stanna|avbryt)\b", low):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("stop", {})],
                raw={"mock": "stop"},
            )

        if re.search(r"\b(autonom|autonomous)\b", low):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("set_mode", {"mode": "autonomous"})],
                raw={"mock": "set_mode_autonomous"},
            )

        if re.search(r"\b(manuell|manual)\b", low):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("set_mode", {"mode": "manual"})],
                raw={"mock": "set_mode_manual"},
            )

        if ("kom hit" in low or "come here" in low) and sender_pos is not None:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("move_to", {"x": sender_pos[0], "y": sender_pos[1]})],
                raw={"mock": "move_to_sender"},
            )

        m_move = re.search(
            r"(?:move_to|gå till|go to)\s+(-?\d+(?:\.\d+)?)\s*[, ]\s*(-?\d+(?:\.\d+)?)",
            low,
        )
        if m_move:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("move_to", {"x": float(m_move.group(1)), "y": float(m_move.group(2))})],
                raw={"mock": "move_to_coords"},
            )

        craft_parsed = _parse_count_and_target(msg, ("craft", "tillverka", "bygg"))
        if craft_parsed is not None and not any(w in low for w in ("modul", "module", "klart", "blueprint", "ghost", "ritning")):
            count, recipe = craft_parsed
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("craft_item", {"recipe_name": recipe, "count": count})],
                raw={"mock": "craft_item"},
            )

        mine_parsed = _parse_count_and_target(msg, ("mine", "gräv", "bryt", "hacka"))
        if mine_parsed is not None:
            count, res = mine_parsed
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("mine_resource", {"resource_name": res, "count": count})],
                raw={"mock": "mine_resource"},
            )

        if any(k in low for k in ("plocka upp", "pickup", "ta upp")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("pickup_items", {})],
                raw={"mock": "pickup_items"},
            )

        m_switch = re.search(r"\b(?:byt\s+till|switch\s+to)\s+([a-zA-Z0-9_-]+)", low)
        if m_switch:
            w = m_switch.group(1).lower()
            args: dict[str, Any] = {} if w in ("bästa", "best", "vapen", "weapon") else {"weapon": w}
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("equip_gear", args)],
                raw={"mock": "equip_gear"},
            )

        if any(k in low for k in ("byt vapen", "utrusta", "equip")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("equip_gear", {})],
                raw={"mock": "equip_gear"},
            )

        if any(k in low for k in ("vakta", "skydda", "guard")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("guard_player", {"player_name": sender})],
                raw={"mock": "guard_player"},
            )

        if any(k in low for k in ("försvara", "defend")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("defend_area", {"anchor": "near_bot"})],
                raw={"mock": "defend_area"},
            )

        if re.search(r"\b(följ|follow)\b", low):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("follow_player", {"player_name": sender, "distance": 4})],
                raw={"mock": "follow_player"},
            )

        if "hoppa in" in low or "enter vehicle" in low:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("enter_vehicle", {"target": sender, "seat": "auto"})],
                raw={"mock": "enter_vehicle"},
            )

        if "hoppa ut" in low or "kliv ur" in low or "exit vehicle" in low:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("exit_vehicle", {})],
                raw={"mock": "exit_vehicle"},
            )

        if any(k in low for k in ("fabriksstatus", "factory summary", "fabrikstatus", "fabrik")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("get_factory_summary", {})],
                raw={"mock": "get_factory_summary"},
            )

        if any(k in low for k in ("gruvutpost", "utpost", "mining outpost", "outpost", "build_outpost")):
            o_args: dict[str, Any] = {
                "include_smelting": (
                    "smält" in low or "smelt" in low or "ugn" in low or "furnace" in low or ("utan smält" not in low and "no smelt" not in low)
                ),
                "include_chests": ("utan kist" not in low and "no chest" not in low),
                "include_defense": any(w in low for w in ("försvar", "turret", "kanon", "defense", "defend", "murar", "wall")),
            }
            if ping_pos is not None:
                o_args["anchor"] = "ping"
            if any(w in low for w in ("elugn", "electric")):
                o_args["tier"] = "electric"
            elif any(w in low for w in ("bränn", "burner", "kolugn")):
                o_args["tier"] = "burner"
            if any(w in low for w in ("liten", "litet", "small")):
                o_args["size"] = "small"
            elif any(w in low for w in ("stor", "stort", "large")):
                o_args["size"] = "large"
            return ChatResponse(content="", tool_calls=[ToolCall("build_outpost", o_args)], raw={"mock": "build_outpost"})

        m_mod = re.search(
            r"(?:bygg modul|build_module|build module)\s+([a-zA-Z0-9_]+)(?:\s+(\d+))?",
            msg,
            re.IGNORECASE,
        )
        if m_mod:
            args: dict[str, Any] = {"module_type": m_mod.group(1).lower()}
            if m_mod.group(2):
                args["count"] = int(m_mod.group(2))
            m_rec = re.search(r"recipe=([a-zA-Z0-9_-]+)", msg, re.IGNORECASE)
            if m_rec:
                args["recipe"] = m_rec.group(1).lower()
            m_anc = re.search(r"anchor=([a-zA-Z0-9_:-]+)", msg, re.IGNORECASE)
            if m_anc:
                args["anchor"] = m_anc.group(1)
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("build_module", args)],
                raw={"mock": "build_module"},
            )

        m_dep = re.search(
            r"\b(?:ge|lägg|transfer)\s+(\d+)\s+([a-zA-Z0-9_-]+)\s+(?:till|i|to)\s+([a-zA-Z0-9_-]+)",
            msg,
            re.IGNORECASE,
        )
        if m_dep:
            return ChatResponse(
                content="",
                tool_calls=[
                    ToolCall(
                        "transfer_items",
                        {
                            "target_id": m_dep.group(3),
                            "item": m_dep.group(2).lower(),
                            "count": int(m_dep.group(1)),
                            "direction": "deposit",
                        },
                    )
                ],
                raw={"mock": "transfer_deposit"},
            )

        m_wd = re.search(
            r"\b(?:hämta|ta|withdraw)\s+(\d+)\s+([a-zA-Z0-9_-]+)\s+(?:från|ur|from)\s+([a-zA-Z0-9_-]+)",
            msg,
            re.IGNORECASE,
        )
        if m_wd:
            return ChatResponse(
                content="",
                tool_calls=[
                    ToolCall(
                        "transfer_items",
                        {
                            "target_id": m_wd.group(3),
                            "item": m_wd.group(2).lower(),
                            "count": int(m_wd.group(1)),
                            "direction": "withdraw",
                        },
                    )
                ],
                raw={"mock": "transfer_withdraw"},
            )

        m_fetch = re.search(
            r"\b(?:hämta|fetch)\s+(\d+)\s+([a-zA-Z0-9_-]+)",
            msg,
            re.IGNORECASE,
        )
        if m_fetch:
            return ChatResponse(
                content="",
                tool_calls=[
                    ToolCall(
                        "fetch_items",
                        {"item": m_fetch.group(2).lower(), "count": int(m_fetch.group(1))},
                    )
                ],
                raw={"mock": "fetch_items"},
            )

        m_req = re.search(
            r"\b(?:be om|beställ|request)\s+(\d+)\s+([a-zA-Z0-9_-]+)",
            msg,
            re.IGNORECASE,
        )
        if m_req:
            return ChatResponse(
                content="",
                tool_calls=[
                    ToolCall(
                        "request_items",
                        {"item": m_req.group(2).lower(), "count": int(m_req.group(1)), "priority": "high"},
                    )
                ],
                raw={"mock": "request_items"},
            )

        if any(k in low for k in ("leverera förfrågan", "uppfyll förfrågan", "fulfill request", "fulfill_request")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("fulfill_request", {})],
                raw={"mock": "fulfill_request"},
            )

        if any(k in low for k in ("lista förfrågningar", "visa förfrågningar", "list requests", "list_requests")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("list_requests", {"status": "active"})],
                raw={"mock": "list_requests"},
            )

        if any(k in low for k in ("teamstatus", "team status", "get_team_status")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("get_team_status", {})],
                raw={"mock": "get_team_status"},
            )

        if any(k in low for k in ("bygg klart", "slutför ghosts", "bygg blueprint", "finish blueprints", "finish ghosts", "build blueprints", "build ghosts", "resume ghosts", "resume_ghosts")):
            args_rg: dict[str, Any] = {}
            if sender_pos is not None:
                args_rg["x"] = sender_pos[0]
                args_rg["y"] = sender_pos[1]
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("resume_ghosts", args_rg)],
                raw={"mock": "resume_ghosts"},
            )

        if any(k in low for k in ("vad saknas", "what is missing", "what's missing", "analysera material", "analyze bom", "analyze_bom")):
            args_bom: dict[str, Any] = {}
            if sender_pos is not None:
                args_bom["x"] = sender_pos[0]
                args_bom["y"] = sender_pos[1]
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("analyze_bom", args_bom)],
                raw={"mock": "analyze_bom"},
            )

        if any(k in low for k in ("skanna", "kolla kistor", "vad finns", "scan")):
            args_scan: dict[str, Any] = {"category": "combat" if any(w in low for w in ("vapen", "weapon", "weapons", "ammo", "strid", "combat")) else "all"}
            if sender_pos is not None:
                args_scan["x"] = sender_pos[0]
                args_scan["y"] = sender_pos[1]
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("scan_nearby_items", args_scan)],
                raw={"mock": "scan_nearby_items"},
            )

        m_smelt = re.search(
            r"\b(?:smält|smelt)\s+(\d+)\s+([a-zA-Z0-9_-]+)",
            msg,
            re.IGNORECASE,
        )
        if m_smelt:
            return ChatResponse(
                content="",
                tool_calls=[
                    ToolCall(
                        "smelt_items",
                        {"item": m_smelt.group(2).lower(), "count": int(m_smelt.group(1))},
                    )
                ],
                raw={"mock": "smelt_items"},
            )

        if any(k in low for k in ("fyll på bränsle", "tanka", "refuel")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("refuel_machines", {})],
                raw={"mock": "refuel_machines"},
            )

        m_tr = re.search(
            r"(?:transfer_items)\s+([a-zA-Z0-9_-]+)\s+([a-zA-Z0-9_-]+)\s+(\d+)",
            msg,
            re.IGNORECASE,
        )
        if m_tr:
            return ChatResponse(
                content="",
                tool_calls=[
                    ToolCall(
                        "transfer_items",
                        {
                            "target_id": m_tr.group(1),
                            "item": m_tr.group(2).lower(),
                            "count": int(m_tr.group(3)),
                            "direction": "deposit",
                        },
                    )
                ],
                raw={"mock": "transfer_cmd"},
            )

        if any(k in low for k in ("rensa plan", "clear plan", "glöm plan")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("clear_plan", {"reason": "player_request"})],
                raw={"mock": "clear_plan"},
            )

        m_plan = re.search(r"\b(?:planera|plan)\s+(.+)$", msg, re.IGNORECASE)
        if m_plan:
            goal = m_plan.group(1).strip()
            if goal:
                return ChatResponse(
                    content="",
                    tool_calls=[ToolCall("set_plan", {"goal": goal, "steps": [goal]})],
                    raw={"mock": "set_plan"},
                )

        m_lm_set = re.search(r"\b(?:spara plats|save landmark|set landmark|set_landmark)\s+([a-zA-Z0-9_-]+)", msg, re.IGNORECASE)
        if m_lm_set:
            lm_args: dict[str, Any] = {"landmark_name": m_lm_set.group(1)}
            if sender_pos is not None:
                lm_args["x"] = sender_pos[0]
                lm_args["y"] = sender_pos[1]
            return ChatResponse(content="", tool_calls=[ToolCall("set_landmark", lm_args)], raw={"mock": "set_landmark"})

        if any(k in low for k in ("lista platser", "list landmarks", "list_landmarks")):
            return ChatResponse(content="", tool_calls=[ToolCall("list_landmarks", {})], raw={"mock": "list_landmarks"})

        m_lm_del = re.search(r"\b(?:ta bort plats|delete landmark|delete_landmark)\s+([a-zA-Z0-9_-]+)", msg, re.IGNORECASE)
        if m_lm_del:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("delete_landmark", {"landmark_name": m_lm_del.group(1)})],
                raw={"mock": "delete_landmark"},
            )

        m_belt = re.search(
            r"\b(?:dra band|connect belts|connect_belts)\s+(?:från|from)\s+([a-zA-Z0-9_:-]+)\s+(?:till|to)\s+([a-zA-Z0-9_:-]+)",
            msg,
            re.IGNORECASE,
        )
        if m_belt:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("connect_belts", {"from": m_belt.group(1), "to": m_belt.group(2)})],
                raw={"mock": "connect_belts"},
            )

        m_pwr = re.search(
            r"\b(?:dra el|extend power|extend_power)\s+(?:från|from)\s+([a-zA-Z0-9_:-]+)\s+(?:till|to)\s+([a-zA-Z0-9_:-]+)",
            msg,
            re.IGNORECASE,
        )
        if m_pwr:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("extend_power", {"from": m_pwr.group(1), "to": m_pwr.group(2)})],
                raw={"mock": "extend_power"},
            )

        m_pipe = re.search(
            r"\b(?:dra rör|connect pipes|connect_pipes)\s+(?:från|from)\s+([a-zA-Z0-9_:-]+)\s+(?:till|to)\s+([a-zA-Z0-9_:-]+)",
            msg,
            re.IGNORECASE,
        )
        if m_pipe:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("connect_pipes", {"from": m_pipe.group(1), "to": m_pipe.group(2)})],
                raw={"mock": "connect_pipes"},
            )

        if any(k in low for k in ("reparera", "repair and rebuild", "repair_and_rebuild", "repair base")):
            r_args: dict[str, Any] = {}
            if sender_pos is not None:
                r_args["x"] = sender_pos[0]
                r_args["y"] = sender_pos[1]
            return ChatResponse(content="", tool_calls=[ToolCall("repair_and_rebuild", r_args)], raw={"mock": "repair_and_rebuild"})

        if any(k in low for k in ("befäst", "bygg turrets", "fortify area", "fortify_area", "fortify")):
            f_args: dict[str, Any] = {"turret_count": 2}
            if sender_pos is not None:
                f_args["x"] = sender_pos[0]
                f_args["y"] = sender_pos[1]
            return ChatResponse(content="", tool_calls=[ToolCall("fortify_area", f_args)], raw={"mock": "fortify_area"})

        m_res = re.search(r"\b(?:forska|research|set_research)\s+([a-zA-Z0-9_-]+)", msg, re.IGNORECASE)
        if m_res:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("set_research", {"technology": m_res.group(1).lower()})],
                raw={"mock": "set_research"},
            )

        if any(k in low for k in ("fyll labb", "supply labs", "supply_labs", "feed labs")):
            return ChatResponse(content="", tool_calls=[ToolCall("supply_labs", {})], raw={"mock": "supply_labs"})

        if any(k in low for k in ("dumpa skräp", "töm ryggsäck", "dump junk", "dump excess", "dump_excess", "empty backpack")):
            return ChatResponse(content="", tool_calls=[ToolCall("dump_excess", {})], raw={"mock": "dump_excess"})

        if any(k in low for k in ("uppgradera", "upgrade area", "upgrade_area", "upgrade")):
            u_args: dict[str, Any] = {}
            if target_pos is not None:
                u_args["x"] = target_pos[0]
                u_args["y"] = target_pos[1]
            return ChatResponse(content="", tool_calls=[ToolCall("upgrade_area", u_args)], raw={"mock": "upgrade_area"})

        if any(k in low for k in ("patrullera", "patrull", "patrol landmarks", "patrol_landmarks", "patrol")):
            return ChatResponse(content="", tool_calls=[ToolCall("patrol_landmarks", {})], raw={"mock": "patrol_landmarks"})

        if any(k in low for k in ("hämta lik", "hämta utrustning", "recover corpse", "recover_corpse")):
            return ChatResponse(content="", tool_calls=[ToolCall("recover_corpse", {})], raw={"mock": "recover_corpse"})

        if ("kom hit" in low or "gå hit" in low or "go here" in low or "here" == low or "här" == low) and ping_pos is not None:
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("move_to", {"x": ping_pos[0], "y": ping_pos[1]})],
                raw={"mock": "move_to_ping"},
            )

        if any(k in low for k in ("status", "var är du", "where are you", "get_state")):
            return ChatResponse(
                content="",
                tool_calls=[ToolCall("get_state", {})],
                raw={"mock": "get_state"},
            )

        return ChatResponse(
            content=f"Hi {sender}! I heard you.",
            tool_calls=[],
            raw={"mock": "chat"},
        )

    @staticmethod
    def _summarize_tool_results(messages: list[dict[str, Any]]) -> ChatResponse:
        tool_msgs: list[dict[str, Any]] = []
        for m in reversed(messages):
            if m.get("role") == "tool":
                tool_msgs.append(m)
            else:
                break
        tool_msgs.reverse()

        latest = tool_msgs[-1]
        tool_name = str(latest.get("name") or "")
        try:
            res = json.loads(str(latest.get("content") or "{}"))
        except json.JSONDecodeError:
            res = {}

        if not res.get("ok"):
            err = res.get("error") or "unknown error"
            return ChatResponse(
                content=f"Could not execute order ({err}).",
                tool_calls=[],
                raw={"mock": "tool_error"},
            )

        if tool_name == "stop":
            reply = "Stopping immediately."
        elif tool_name == "move_to":
            reply = "Understood, heading there now."
        elif tool_name == "craft_item":
            reply = "Okay, crafting that now."
        elif tool_name == "mine_resource":
            reply = "Starting to mine resources now."
        elif tool_name == "follow_player":
            reply = "Following you!"
        elif tool_name == "enter_vehicle":
            reply = "Boarding the vehicle!"
        elif tool_name == "exit_vehicle":
            reply = "Exiting the vehicle."
        elif tool_name == "set_mode":
            reply = f"Switching mode to {res.get('mode', 'unknown')}."
        elif tool_name == "build_module":
            reply = f"Building module {res.get('module_type', 'factory')} ({res.get('entity_count', '?')} entities)."
        elif tool_name == "build_outpost":
            reply = f"Establishing mining outpost at {res.get('landmark', 'target')} ({res.get('entity_count', '?')} entities)."
        elif tool_name == "transfer_items":
            reply = "Moving the items now."
        elif tool_name == "equip_gear":
            weapon = res.get("weapon") or "no weapon"
            reply = f"Equipped {weapon} ({res.get('ammo_count', 0)} rounds)."
        elif tool_name == "pickup_items":
            reply = "Picking up items from the ground."
        elif tool_name == "defend_area":
            reply = "Defending the area now."
        elif tool_name == "guard_player":
            reply = "Guarding and following you!"
        elif tool_name == "scan_nearby_items":
            reply = "Scanned nearby chests, belts, machines, and ground drops."
        elif tool_name == "fetch_items":
            reply = "Locating and fetching the requested items now."
        elif tool_name == "smelt_items":
            reply = "Loading furnaces and smelting materials now."
        elif tool_name == "refuel_machines":
            reply = "Refueling nearby machines now."
        elif tool_name == "resume_ghosts":
            reply = "Resuming construction on placed blueprints and ghosts now."
        elif tool_name == "analyze_bom":
            next_act = res.get("next_action") or {}
            reply = f"Analyzed bill of materials ({res.get('ghost_count', 0)} ghosts, next step: {next_act.get('action', 'done')})."
        elif tool_name == "request_items":
            req_obj = res.get("request") or {}
            reply = f"Posted material request #{req_obj.get('id', '?')} ({req_obj.get('item', '?')} x{req_obj.get('count', '?')})."
        elif tool_name == "fulfill_request":
            reply = "Picking up and delivering the team request now."
        elif tool_name == "list_requests":
            reqs = res.get("requests")
            cnt = len(reqs) if isinstance(reqs, list) else 0
            reply = f"There are {cnt} active team requests."
        elif tool_name == "cancel_request":
            reply = "Cancelled the material request."
        elif tool_name == "get_team_status":
            reply = f"The team has {res.get('open_count', 0)} open requests."
        elif tool_name == "connect_belts":
            reply = f"Routing transport belts ({res.get('entity_count', '?')} segments)."
        elif tool_name == "extend_power":
            reply = f"Extending electric pole chain ({res.get('entity_count', '?')} poles)."
        elif tool_name == "connect_pipes":
            reply = f"Routing pipe line ({res.get('entity_count', '?')} segments)."
        elif tool_name == "repair_and_rebuild":
            reply = "Scanning and repairing/rebuilding damaged factory structures."
        elif tool_name == "fortify_area":
            reply = "Fortifying area with gun turrets and ammunition."
        elif tool_name == "set_research":
            reply = f"Started research: {res.get('current_research') or res.get('technology', '?')}."
        elif tool_name == "supply_labs":
            reply = "Fetching science packs to load nearby research labs."
        elif tool_name == "dump_excess":
            reply = "Dumping excess items into the nearest unfiltered chest."
        elif tool_name == "upgrade_area":
            reply = "Upgrading nearby structures to the next tier."
        elif tool_name == "patrol_landmarks":
            reply = "Starting security patrol between base landmarks."
        elif tool_name == "recover_corpse":
            reply = "Heading out to recover dropped corpse equipment."
        elif tool_name == "set_landmark":
            lm = res.get("landmark") or {}
            reply = f"Saved landmark '{lm.get('name', '?')}'."
        elif tool_name == "list_landmarks":
            reply = f"There are {res.get('count', 0)} saved base landmarks."
        elif tool_name == "delete_landmark":
            reply = f"Deleted landmark '{res.get('deleted', '?')}'."
        elif tool_name == "set_plan":
            plan_obj = res.get("plan") or {}
            reply = f"Set active plan: {plan_obj.get('goal', 'unknown')}."
        elif tool_name == "update_plan_step":
            reply = f"Updated plan step {res.get('step_id', '?')} to {res.get('status', '?')}."
        elif tool_name == "clear_plan":
            reply = "Cleared the active working plan."
        elif tool_name == "get_factory_summary":
            pwr = res.get("power") or {}
            reply = f"Factory produces {pwr.get('production_kw', 0)} kW and consumes {pwr.get('consumption_kw', 0)} kW."
        elif tool_name == "get_state":
            pos = res.get("position") or {}
            reply = f"Standing at ({pos.get('x', '?')}, {pos.get('y', '?')}) in {res.get('mode', '?')} mode."
        else:
            reply = "Order received."

        return ChatResponse(content=reply, tool_calls=[], raw={"mock": "tool_summary"})
