#!/usr/bin/env python3
"""Start a local dedicated Factorio 2.1 server with RCON enabled and separate write-data."""

from __future__ import annotations

import argparse
import configparser
import json
import os
import signal
import subprocess
import sys
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from bridge.config import load_dotenv  # noqa: E402


DEFAULT_FACTORIO_BIN = (
    Path.home() / ".local/share/Steam/steamapps/common/Factorio/bin/x64/factorio"
)
DEFAULT_MODS_DIR = Path.home() / ".factorio/mods"


def resolve_factorio_bin(cli_path: str | None) -> Path:
    candidate = Path(
        cli_path or os.environ.get("FACTORIO_BIN") or DEFAULT_FACTORIO_BIN
    ).expanduser()
    if not candidate.exists():
        raise SystemExit(f"Factorio binary not found: {candidate}")
    return candidate


def prepare_local_server_env(
    repo_root: Path,
    factorio_bin: Path,
    server_dir: Path,
) -> tuple[Path, Path]:
    write_data = server_dir / "write-data"
    saves_dir = server_dir / "saves"
    write_data.mkdir(parents=True, exist_ok=True)
    saves_dir.mkdir(parents=True, exist_ok=True)

    factorio_root = factorio_bin.resolve().parent.parent.parent
    read_data = factorio_root / "data"
    if not (read_data / "base").is_dir():
        raise SystemExit(f"Factorio read-data directory missing base/: {read_data}")

    config_ini = server_dir / "config.ini"
    cp = configparser.ConfigParser()
    cp["path"] = {
        "read-data": str(read_data),
        "write-data": str(write_data),
    }
    with config_ini.open("w", encoding="utf-8") as fh:
        cp.write(fh, space_around_delimiters=False)

    server_settings_path = server_dir / "server-settings.json"
    if not server_settings_path.is_file():
        settings = {
            "name": "Factorio AI Companion (Local)",
            "description": "Local dedicated server with AI Companion RCON enabled",
            "tags": ["ai-companion"],
            "max_players": 8,
            "visibility": {"public": False, "lan": True},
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
            "allow_commands": "admins-only",
            "autosave_interval": 10,
            "autosave_slots": 3,
            "afk_autokick_interval": 0,
            "auto_pause": True,
            "auto_pause_when_players_connect": False,
            "only_admins_can_pause_the_game": False,
            "autosave_only_on_server": True,
            "non_blocking_saving": False,
        }
        server_settings_path.write_text(
            json.dumps(settings, indent=2) + "\n", encoding="utf-8"
        )

    return config_ini, server_settings_path


def main(argv: list[str] | None = None) -> int:
    dotenv = load_dotenv(REPO_ROOT / ".env")
    default_rcon_port = int(os.environ.get("RCON_PORT") or dotenv.get("RCON_PORT") or 27015)
    default_rcon_pass = os.environ.get("RCON_PASSWORD") or dotenv.get("RCON_PASSWORD") or "testpass"

    parser = argparse.ArgumentParser(
        description="Start local dedicated Factorio 2.1 server with RCON enabled."
    )
    parser.add_argument("--factorio-bin", default=None, help="Path to factorio binary")
    parser.add_argument(
        "--mods-dir",
        default=str(DEFAULT_MODS_DIR),
        help="Factorio mods directory (default: ~/.factorio/mods)",
    )
    parser.add_argument(
        "--save",
        default=str(REPO_ROOT / ".local-server/saves/ai-world.zip"),
        help="Path to save file (created automatically if missing)",
    )
    parser.add_argument("--port", type=int, default=34197, help="Multiplayer UDP game port")
    parser.add_argument("--rcon-port", type=int, default=default_rcon_port, help="RCON TCP port")
    parser.add_argument("--rcon-password", default=default_rcon_pass, help="RCON password")
    args = parser.parse_args(argv)

    factorio_bin = resolve_factorio_bin(args.factorio_bin)
    mods_dir = Path(args.mods_dir).expanduser()
    if not mods_dir.is_dir():
        raise SystemExit(f"Mods directory not found: {mods_dir}")

    server_dir = REPO_ROOT / ".local-server"
    config_ini, server_settings = prepare_local_server_env(REPO_ROOT, factorio_bin, server_dir)

    save_path = Path(args.save).expanduser()
    if not save_path.is_absolute():
        save_path = (REPO_ROOT / save_path).resolve()
    save_path.parent.mkdir(parents=True, exist_ok=True)

    if not save_path.is_file():
        print(f"Creating new world save at: {save_path}")
        create_res = subprocess.run(
            [
                str(factorio_bin),
                "-c",
                str(config_ini),
                "--mod-directory",
                str(mods_dir),
                "--create",
                str(save_path),
            ],
            cwd=str(REPO_ROOT),
            check=False,
        )
        if create_res.returncode != 0 or not save_path.is_file():
            return create_res.returncode or 1

    print(
        f"Starting Factorio dedicated server on UDP :{args.port} | "
        f"RCON 127.0.0.1:{args.rcon_port} | Save: {save_path}"
    )
    cmd = [
        str(factorio_bin),
        "-c",
        str(config_ini),
        "--mod-directory",
        str(mods_dir),
        "--start-server",
        str(save_path),
        "--port",
        str(args.port),
        "--rcon-port",
        str(args.rcon_port),
        "--rcon-password",
        args.rcon_password,
        "--server-settings",
        str(server_settings),
    ]
    proc = subprocess.Popen(cmd, cwd=str(REPO_ROOT))

    def _forward_sig(_signum: int, _frame: object) -> None:
        if proc.poll() is None:
            proc.send_signal(signal.SIGTERM)

    signal.signal(signal.SIGINT, _forward_sig)
    signal.signal(signal.SIGTERM, _forward_sig)

    return proc.wait()


if __name__ == "__main__":
    raise SystemExit(main())
