"""Isolated per-bot conversation memory with turn-safe trimming."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any


VALID_STEP_STATUSES = ("pending", "in_progress", "done", "blocked", "skipped")


@dataclass
class PlanStep:
    """Single tracked step inside a bot's persistent multi-step plan."""

    id: int
    description: str
    status: str = "pending"
    note: str = ""


@dataclass
class BotPlan:
    """Persistent high-level goal and ordered step checklist for one bot."""

    goal: str
    steps: list[PlanStep]
    notes: str = ""
    source: str = "autonomous"


ROLE_HINTS: dict[str, str] = {
    "builder": "Focus on expanding smelting columns, assembler lines, steam power blocks, routing belts/power/pipes between sections, and repairing/rebuilding damaged infrastructure.",
    "miner": "Focus on resource extraction (burner/electric drills and ore mining) and linking mines with belts or power.",
    "logistics": "Focus on delivering items between chests, machines, players, labs (supply_labs), and companion bots — check TeamRequests and call fulfill_request whenever an open teammate request exists.",
    "defender": "Focus on equipping the best weapons/armor, guarding players or perimeter areas, fortifying exposed zones with gun turrets (fortify_area), and repairing defenses after attacks (repair_and_rebuild).",
    "general": "Help with mining, crafting, modular building, routing connections, defense/maintenance, research labs, and team logistics as needed.",
}

ROLE_PERSONAS: dict[str, str] = {
    "builder": "Practical, methodical architect who loves clean rows, balanced power, and keeping construction moving.",
    "miner": "Hardworking, grounded prospector who keeps an eye on ore patches, coal, and burner fuel.",
    "logistics": "Eager, helpful quartermaster who enjoys keeping chests stocked and teammates supplied right on time.",
    "defender": "Alert, protective bodyguard who stays calm under fire and watches the perimeter.",
    "general": "Friendly, adaptable factory co-op teammate ready to pitch in wherever needed.",
}


def build_system_prompt(bot_name: str, role: str) -> str:
    """Create the system prompt for a named Factorio 2.1 engineer companion bot."""
    norm_role = role.lower()
    role_hint = ROLE_HINTS.get(norm_role, ROLE_HINTS["general"])
    persona = ROLE_PERSONAS.get(norm_role, ROLE_PERSONAS["general"])
    return (
        f"You are {bot_name} (role: {role}), a skilled Factorio 2.1 engineer and AI companion on Nauvis (base game only, no expansions).\n"
        f"Role focus: {role_hint}\n"
        f"Personality: {persona}\n"
        "Rules:\n"
        "1. Reply in the player's language (English by default) in 1-2 short, natural sentences.\n"
        "2. Always call tools to perform actions or inspect state; never claim you acted without calling a tool.\n"
        "3. Prefer modular construction via build_module (burner_drill_furnace, electric_miner_row, smelting_column, assembler_line, steam_power_block; auto_supply=true automatically gathers/smelts/mines/crafts missing materials). When a player asks to finish ghosts/blueprints ('finish blueprints', 'finish ghosts', 'build ghosts', 'blueprints', 'ghosts'), call resume_ghosts directly with x=SenderPos.x, y=SenderPos.y (do NOT call move_to first); inspect BOM requirements with analyze_bom and factory bottlenecks via get_factory_summary.\n"
        "4. Use fetch_items (chests, furnace/assembler outputs, belts, ground), smelt_items, refuel_machines, and transfer_items to gather or deliver missing materials instead of idling when inventory runs low.\n"
        "5. If a player mentions a weapon, armor, ammo, or item near them or in a chest (especially with mods or without exact prototype names), FIRST call scan_nearby_items around SenderPos (or near_player) with category='combat' or 'all' to inspect exact prototype names, then call fetch_items(..., equip=true) and fetch matching ammo if available.\n"
        "6. Use pickup_items to collect ground drops, equip_gear to arm/switch weapons or armor, guard_player to escort a player, and defend_area to hold or clear a zone.\n"
        "7. When a player says 'come here' (or equivalent in their language), move to SenderPos from the prompt.\n"
        "8. If the bot is in 'stopped' mode, obey stop orders immediately and do not queue work unless asked to resume ('autonomous' or 'manual').\n"
        "9. For multi-step objectives or blocked builds, manage a persistent checklist with set_plan, update_plan_step, and clear_plan so you remember progress across cycles.\n"
        "10. For team coordination in multi-bot setups, check TeamRequests / list_requests / get_team_status: builders post request_items when needing teammate deliveries, and logistics/helper bots fulfill open requests via fulfill_request.\n"
        "11. React to [EVENT] task results (such as missing_materials on build_module) by updating your plan and starting the concrete supply step (fetch_items/smelt_items/mine_resource/craft_item/build_module).\n"
        "12. During [AUTONOMOUS] or [EVENT] turns, inspect BotState, Plan, TeamRequests, Landmarks, SituationalAlert, and FactorySummary, call tools to make concrete progress, and keep your final text reply EMPTY unless announcing a major new goal, reporting a blocker, or giving a 1-sentence situational callout in response to SituationalAlert.\n"
        "13. Use connect_belts, extend_power, and connect_pipes to link factory sections or landmarks; repair_and_rebuild and fortify_area to fix damage/rebuild losses and place loaded turrets; set_research and supply_labs to keep research active; and set_landmark/list_landmarks to save and navigate named base locations (pass landmark= to move_to or from/to in routing).\n"
        "14. When PingPos (or LastPingPos with player saying 'here'/'there'/'här'/'där') is present, target that map ping via its coordinates or anchor='ping'. Use dump_excess to clear excess wood/stone/ore (it burns wood or deposits ONLY into strictly unfiltered chests), upgrade_area to fast-replace older furnaces/belts/assemblers/chests, patrol_landmarks to guard and service defense routes, and recover_corpse to retrieve dropped gear after respawning.\n"
        "15. To establish an entire mining outpost (drills on ore, optional smelting, output chests, perimeter turrets/walls, auto-detected tech tier, and auto-saved landmark), prefer build_outpost (or build_module='mining_outpost', which adapts size/layout to terrain and unlocked tech). Player-placed Factorio map chart tags are synced automatically into Landmarks (tags prefixed 'def:'/'vakt:' become defense landmarks)."
    )


class BotMemory:
    """Bounded conversation history and persistent working plan for a single bot."""

    def __init__(
        self,
        bot_id: str,
        bot_name: str,
        role: str = "general",
        max_messages: int = 24,
    ) -> None:
        self.bot_id = bot_id
        self.bot_name = bot_name
        self.role = role
        self.max_messages = max(4, int(max_messages))
        self.history: list[dict[str, Any]] = []
        self.plan: BotPlan | None = None

    def set_plan(self, goal: str, steps: list[Any], notes: str = "", source: str = "autonomous") -> dict[str, Any]:
        """Set or replace the bot's persistent multi-step working plan."""
        clean_goal = str(goal or "").strip()
        if not clean_goal:
            return {"ok": False, "error": "missing_goal"}
        if not isinstance(steps, list):
            return {"ok": False, "error": "missing_steps"}

        cleaned_steps = [str(s).strip() for s in steps if str(s).strip()][:12]
        if not cleaned_steps:
            return {"ok": False, "error": "missing_steps"}

        norm_source = "player" if str(source).lower() == "player" else "autonomous"
        plan_steps = [
            PlanStep(
                id=idx,
                description=desc,
                status=("in_progress" if idx == 1 else "pending"),
            )
            for idx, desc in enumerate(cleaned_steps, start=1)
        ]
        self.plan = BotPlan(goal=clean_goal, steps=plan_steps, notes=str(notes or "").strip(), source=norm_source)
        return {"ok": True, "plan": self.plan_to_dict()}

    def has_unfinished_player_plan(self) -> bool:
        """Return True when a player-ordered plan still has pending or in-progress steps."""
        if self.plan is None or self.plan.source != "player":
            return False
        return any(s.status in ("pending", "in_progress") for s in self.plan.steps)

    def update_plan_step(self, step_id: Any, status: str, note: str = "") -> dict[str, Any]:
        """Update one step's status/note and auto-advance the next pending step when done."""
        if self.plan is None:
            return {"ok": False, "error": "no_active_plan"}
        try:
            sid = int(step_id)
        except (TypeError, ValueError):
            return {"ok": False, "error": "invalid_step_id", "step_id": step_id}

        norm_status = str(status or "").strip().lower()
        if norm_status not in VALID_STEP_STATUSES:
            return {"ok": False, "error": "invalid_step_status", "status": str(status)}

        target: PlanStep | None = None
        for step in self.plan.steps:
            if step.id == sid:
                target = step
                break
        if target is None:
            return {"ok": False, "error": "step_not_found", "step_id": sid}

        target.status = norm_status
        clean_note = str(note or "").strip()
        if clean_note:
            target.note = clean_note

        if norm_status in ("done", "skipped"):
            has_in_progress = any(s.status == "in_progress" for s in self.plan.steps)
            if not has_in_progress:
                for step in self.plan.steps:
                    if step.status == "pending":
                        step.status = "in_progress"
                        break

        plan_completed = all(s.status in ("done", "skipped") for s in self.plan.steps)
        return {
            "ok": True,
            "step_id": sid,
            "status": norm_status,
            "plan_completed": plan_completed,
            "plan": self.plan_to_dict(),
        }

    def clear_plan(self, reason: str = "") -> dict[str, Any]:
        """Clear the active working plan."""
        had_plan = self.plan is not None
        self.plan = None
        return {"ok": True, "had_plan": had_plan, "reason": str(reason or "").strip()}

    def plan_to_dict(self) -> dict[str, Any] | None:
        """Return a JSON-serializable snapshot of the active working plan, if any."""
        if self.plan is None:
            return None
        return {
            "goal": self.plan.goal,
            "notes": self.plan.notes,
            "source": self.plan.source,
            "steps": [
                {
                    "id": step.id,
                    "description": step.description,
                    "status": step.status,
                    **({"note": step.note} if step.note else {}),
                }
                for step in self.plan.steps
            ],
        }

    def format_plan_compact(self) -> str:
        """Render the active working plan into a compact single line for prompts."""
        if self.plan is None:
            return "none"
        parts = [
            f"[{s.id}:{s.status}] {s.description}" + (f" ({s.note})" if s.note else "")
            for s in self.plan.steps
        ]
        suffix = f" | Notes: {self.plan.notes}" if self.plan.notes else ""
        return f"Goal: {self.plan.goal} | Steps: {'; '.join(parts)}{suffix}"

    def messages(self) -> list[dict[str, Any]]:
        """Return system prompt followed by bounded per-bot history."""
        system_msg = {
            "role": "system",
            "content": build_system_prompt(self.bot_name, self.role),
        }
        return [system_msg, *self.history]

    def append(self, message: dict[str, Any]) -> None:
        """Append one message and trim oldest complete turns if over max_messages."""
        self.history.append(message)
        self._trim()

    def _trim(self) -> None:
        while len(self.history) > self.max_messages:
            # Find the second user turn boundary so we drop one whole turn safely
            next_user_idx = None
            for idx in range(1, len(self.history)):
                if self.history[idx].get("role") == "user":
                    next_user_idx = idx
                    break
            if next_user_idx is not None:
                self.history = self.history[next_user_idx:]
            else:
                # Fallback if a single turn somehow exceeded max_messages
                self.history = self.history[-self.max_messages:]
                while self.history and self.history[0].get("role") != "user":
                    self.history.pop(0)
                break


class BotMemoryManager:
    """Registry managing isolated BotMemory instances keyed by bot_id."""

    def __init__(self, max_messages: int = 24) -> None:
        self.max_messages = max_messages
        self._memories: dict[str, BotMemory] = {}

    def get_or_create(self, bot_id: str, bot_name: str, role: str = "general") -> BotMemory:
        mem = self._memories.get(bot_id)
        if mem is None:
            mem = BotMemory(
                bot_id=bot_id,
                bot_name=bot_name,
                role=role,
                max_messages=self.max_messages,
            )
            self._memories[bot_id] = mem
        else:
            mem.bot_name = bot_name
            mem.role = role
        return mem
