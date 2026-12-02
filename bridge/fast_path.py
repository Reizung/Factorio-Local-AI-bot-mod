"""Sub-second rule-based fast-path matcher for urgent/simple player commands."""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Any, Iterable

from bridge.ollama import ToolCall


@dataclass
class FastPathMatch:
    """Matched unambiguous command ready to execute without an LLM round-trip."""

    tool_call: ToolCall
    reply: str
    label: str


_MULTI_CLAUSE_RE = re.compile(
    r"\b(?:and|then|och|sedan|sen|after|before|also|plus)\b|[,;&]",
    re.IGNORECASE,
)

_STOP_EN = {"stop", "halt", "freeze"}
_STOP_SV = {"stopp", "stanna", "avbryt"}
_COME_EN = {"come here", "come to me"}
_COME_SV = {"kom hit", "kom till mig"}
_FOLLOW_EN = {"follow", "follow me"}
_FOLLOW_SV = {"följ", "följ mig"}
_GUARD_EN = {"guard me", "protect me"}
_GUARD_SV = {"vakta mig", "skydda mig"}
_AUTO_EN = {"autonomous", "auto mode", "auto"}
_AUTO_SV = {"autonom", "autonomt läge"}
_MANUAL_EN = {"manual", "manual mode"}
_MANUAL_SV = {"manuell", "manuellt läge"}
_ENTER_EN = {"enter vehicle", "get in", "hop in"}
_ENTER_SV = {"hoppa in", "kliv in"}
_EXIT_EN = {"exit vehicle", "get out", "hop out"}
_EXIT_SV = {"hoppa ut", "kliv ur"}
_DUMP_EN = {"dump junk", "empty backpack", "dump excess"}
_DUMP_SV = {"dumpa skräp", "töm ryggsäcken", "töm ryggsäck"}
_PING_MOVE_WORDS = {
    "",
    "here",
    "här",
    "dit",
    "hit",
    "come here",
    "go here",
    "move here",
    "walk here",
    "kom hit",
    "gå hit",
    "gå dit",
}
_GPS_TAG_RE = re.compile(r"\[gps=[^\]]+\]", re.IGNORECASE)


def _strip_addressing(message: str, bot_names: Iterable[str] | None = None) -> str:
    tokens = message.strip().split()
    if not tokens:
        return ""

    names_low = {str(n).strip().lower() for n in (bot_names or ()) if str(n).strip()}

    # Drop leading @mentions (@Ada, @all, @alla) or bare addressed bot names ("Ada," / "Ada:")
    while tokens:
        first = tokens[0]
        low = first.lower()
        clean = low.rstrip(":,!?.")
        if low.startswith("@"):
            tokens.pop(0)
            continue
        if names_low and clean in names_low and (len(tokens) > 1):
            tokens.pop(0)
            continue
        if first.endswith((":", ",")) and clean in names_low:
            tokens.pop(0)
            continue
        break

    # Also remove trailing @all / @name mentions if user typed "stop @all"
    while tokens and tokens[-1].lower().startswith("@"):
        tokens.pop()

    joined = " ".join(tokens).strip(" \t\r\n.,!?;:")
    return re.sub(r"\s+", " ", joined).lower()


def match_fast_path(
    message: str,
    sender_name: str,
    sender_pos: dict[str, Any] | None = None,
    bot_names: Iterable[str] | None = None,
    *,
    ping_pos: dict[str, Any] | None = None,
) -> FastPathMatch | None:
    """Match short, single-intent urgent commands directly without calling the LLM."""
    if not isinstance(message, str) or not message.strip():
        return None

    if _GPS_TAG_RE.search(message):
        no_gps_msg = _GPS_TAG_RE.sub(" ", message)
        ping_cmd = _strip_addressing(no_gps_msg, bot_names=bot_names)
        if ping_cmd in _PING_MOVE_WORDS and not _MULTI_CLAUSE_RE.search(ping_cmd):
            if isinstance(ping_pos, dict) and "x" in ping_pos and "y" in ping_pos:
                x = float(ping_pos["x"])
                y = float(ping_pos["y"])
                is_sv = ping_cmd in ("här", "dit", "hit", "kom hit", "gå hit", "gå dit")
                reply = "Går till kartpingen!" if is_sv else "Heading to your ping!"
                return FastPathMatch(ToolCall("move_to", {"x": x, "y": y}), reply, "Moving to ping")
        return None

    # Reject compound instructions so multi-step orders always go to the LLM
    stripped_addr = _strip_addressing(message, bot_names=bot_names)
    if not stripped_addr:
        return None
    if _MULTI_CLAUSE_RE.search(stripped_addr):
        return None

    if stripped_addr in _STOP_EN:
        return FastPathMatch(ToolCall("stop", {}), "Stopping immediately.", "Stopping")
    if stripped_addr in _STOP_SV:
        return FastPathMatch(ToolCall("stop", {}), "Stannar omedelbart.", "Stopping")

    if stripped_addr in _COME_EN or stripped_addr in _COME_SV:
        if isinstance(sender_pos, dict) and "x" in sender_pos and "y" in sender_pos:
            x = float(sender_pos["x"])
            y = float(sender_pos["y"])
            reply = "On my way!" if stripped_addr in _COME_EN else "Jag kommer dit!"
            return FastPathMatch(ToolCall("move_to", {"x": x, "y": y}), reply, "Moving to player")
        return None

    if stripped_addr in _FOLLOW_EN:
        return FastPathMatch(
            ToolCall("follow_player", {"player_name": sender_name, "distance": 4}),
            "Following you now!",
            f"Following {sender_name}",
        )
    if stripped_addr in _FOLLOW_SV:
        return FastPathMatch(
            ToolCall("follow_player", {"player_name": sender_name, "distance": 4}),
            "Jag följer efter dig!",
            f"Following {sender_name}",
        )

    if stripped_addr in _GUARD_EN:
        return FastPathMatch(
            ToolCall("guard_player", {"player_name": sender_name}),
            "Guarding you now!",
            f"Guarding {sender_name}",
        )
    if stripped_addr in _GUARD_SV:
        return FastPathMatch(
            ToolCall("guard_player", {"player_name": sender_name}),
            "Vaktar och skyddar dig!",
            f"Guarding {sender_name}",
        )

    if stripped_addr in _AUTO_EN:
        return FastPathMatch(
            ToolCall("set_mode", {"mode": "autonomous"}),
            "Switching to autonomous mode.",
            "Autonomous mode",
        )
    if stripped_addr in _AUTO_SV:
        return FastPathMatch(
            ToolCall("set_mode", {"mode": "autonomous"}),
            "Byter till autonomt läge.",
            "Autonomous mode",
        )

    if stripped_addr in _MANUAL_EN:
        return FastPathMatch(
            ToolCall("set_mode", {"mode": "manual"}),
            "Switching to manual mode.",
            "Manual mode",
        )
    if stripped_addr in _MANUAL_SV:
        return FastPathMatch(
            ToolCall("set_mode", {"mode": "manual"}),
            "Byter till manuellt läge.",
            "Manual mode",
        )

    if stripped_addr in _ENTER_EN:
        return FastPathMatch(
            ToolCall("enter_vehicle", {"target": sender_name, "seat": "auto"}),
            "Hopping into the vehicle!",
            "Boarding vehicle",
        )
    if stripped_addr in _ENTER_SV:
        return FastPathMatch(
            ToolCall("enter_vehicle", {"target": sender_name, "seat": "auto"}),
            "Hoppar in i fordonet!",
            "Boarding vehicle",
        )

    if stripped_addr in _EXIT_EN:
        return FastPathMatch(
            ToolCall("exit_vehicle", {}),
            "Exiting the vehicle.",
            "Exiting vehicle",
        )
    if stripped_addr in _EXIT_SV:
        return FastPathMatch(
            ToolCall("exit_vehicle", {}),
            "Kliver ur fordonet.",
            "Exiting vehicle",
        )

    if stripped_addr in _DUMP_EN:
        return FastPathMatch(
            ToolCall("dump_excess", {}),
            "Dumping excess junk into an unfiltered chest now.",
            "Tidying backpack",
        )
    if stripped_addr in _DUMP_SV:
        return FastPathMatch(
            ToolCall("dump_excess", {}),
            "Dumpar överskott i närmaste ofiltrerade kista!",
            "Tidying backpack",
        )

    return None
