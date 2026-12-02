#!/usr/bin/env python3
"""Package Factorio 2.1 ai-companion release zips and verify with Factorio headless."""

from __future__ import annotations

import argparse
import configparser
import json
import os
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_FACTORIO_BIN = (
    Path.home() / ".local/share/Steam/steamapps/common/Factorio/bin/x64/factorio"
)


def resolve_factorio_bin(cli_path: str | None) -> Path:
    candidate = Path(
        cli_path or os.environ.get("FACTORIO_BIN") or DEFAULT_FACTORIO_BIN
    ).expanduser()
    if not candidate.exists():
        raise SystemExit(f"Factorio binary not found: {candidate}")
    return candidate


def read_mod_metadata(mod_dir: Path) -> tuple[str, str]:
    info_path = mod_dir / "info.json"
    info = json.loads(info_path.read_text(encoding="utf-8"))
    name = str(info["name"])
    version = str(info["version"])
    return name, version


def _add_file_deterministic(zf: zipfile.ZipFile, src: Path, arcname: str) -> None:
    zi = zipfile.ZipInfo.from_file(src, arcname=arcname)
    # Fixed timestamp inside zip for reproducible clean builds
    zi.date_time = (2026, 12, 2, 12, 0, 0)
    zi.compress_type = zipfile.ZIP_DEFLATED
    zf.writestr(zi, src.read_bytes())


def build_mod_zip(repo_root: Path, out_dir: Path) -> tuple[Path, str, str]:
    mod_dir = repo_root / "mod"
    mod_name, version = read_mod_metadata(mod_dir)
    top_dir = f"{mod_name}_{version}"
    mod_zip_path = out_dir / f"{top_dir}.zip"
    if mod_zip_path.exists():
        mod_zip_path.unlink()

    files: list[tuple[Path, str]] = [
        (mod_dir / "info.json", f"{top_dir}/info.json"),
        (mod_dir / "control.lua", f"{top_dir}/control.lua"),
    ]
    for lua_file in sorted((mod_dir / "scripts").glob("*.lua")):
        files.append((lua_file, f"{top_dir}/scripts/{lua_file.name}"))

    with zipfile.ZipFile(mod_zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for src, arc in files:
            _add_file_deterministic(zf, src, arc)

    return mod_zip_path, mod_name, version


def build_complete_bundle_zip(
    repo_root: Path,
    out_dir: Path,
    mod_zip_path: Path,
    version: str,
) -> Path:
    bundle_root = f"factorio-ai-companion-{version}"
    bundle_zip_path = out_dir / f"{bundle_root}-complete.zip"
    if bundle_zip_path.exists():
        bundle_zip_path.unlink()

    entries: list[tuple[Path, str]] = [
        (repo_root / "INSTRUCTIONS.txt", f"{bundle_root}/INSTRUCTIONS.txt"),
        (repo_root / "README.md", f"{bundle_root}/README.md"),
        (repo_root / ".env.example", f"{bundle_root}/.env.example"),
        (mod_zip_path, f"{bundle_root}/{mod_zip_path.name}"),
        (repo_root / "scripts/start_local_server.py", f"{bundle_root}/scripts/start_local_server.py"),
    ]

    for py_file in sorted((repo_root / "bridge").glob("*.py")):
        entries.append((py_file, f"{bundle_root}/bridge/{py_file.name}"))

    entries.append((repo_root / "mod/info.json", f"{bundle_root}/mod/info.json"))
    entries.append((repo_root / "mod/control.lua", f"{bundle_root}/mod/control.lua"))
    for lua_file in sorted((repo_root / "mod/scripts").glob("*.lua")):
        entries.append((lua_file, f"{bundle_root}/mod/scripts/{lua_file.name}"))

    with zipfile.ZipFile(bundle_zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for src, arc in entries:
            if not src.is_file():
                raise SystemExit(f"Missing expected release file: {src}")
            _add_file_deterministic(zf, src, arc)

    return bundle_zip_path


def verify_mod_zip_with_factorio(
    repo_root: Path,
    mod_zip_path: Path,
    mod_name: str,
    factorio_bin: Path,
) -> None:
    verify_dir = repo_root / ".test-env/zip-verify"
    if verify_dir.exists():
        shutil.rmtree(verify_dir)
    mods_dir = verify_dir / "mods"
    write_dir = verify_dir / "write-data"
    mods_dir.mkdir(parents=True, exist_ok=True)
    write_dir.mkdir(parents=True, exist_ok=True)

    shutil.copy2(mod_zip_path, mods_dir / mod_zip_path.name)
    mod_list = {
        "mods": [
            {"name": "base", "enabled": True},
            {"name": "space-age", "enabled": False},
            {"name": "quality", "enabled": False},
            {"name": "elevated-rails", "enabled": False},
            {"name": "recycler", "enabled": False},
            {"name": mod_name, "enabled": True},
        ]
    }
    (mods_dir / "mod-list.json").write_text(json.dumps(mod_list, indent=2) + "\n", encoding="utf-8")

    factorio_root = factorio_bin.resolve().parent.parent.parent
    read_data = factorio_root / "data"
    config_ini = verify_dir / "config.ini"
    cp = configparser.ConfigParser()
    cp["path"] = {"read-data": str(read_data), "write-data": str(write_dir)}
    with config_ini.open("w", encoding="utf-8") as fh:
        cp.write(fh, space_around_delimiters=False)

    proc = subprocess.run(
        [
            str(factorio_bin),
            "-c",
            str(config_ini),
            "--mod-directory",
            str(mods_dir),
            "--check-unused-prototype-data",
            "--dump-data",
        ],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=120.0,
        check=False,
    )
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode != 0:
        raise SystemExit(f"Factorio failed loading {mod_zip_path.name} (rc={proc.returncode}):\n{combined}")
    if mod_name not in combined:
        raise SystemExit(f"Factorio output did not mention {mod_name}:\n{combined}")
    for line in combined.splitlines():
        if "Finished checking unused prototype data" in line:
            continue
        low = line.lower()
        if any(m in low for m in ("script error", "error modmanager", "luaexception", "not accessed")):
            raise SystemExit(f"Unexpected Factorio error/warning for zip mod: {line}")

    print(f"PASS Verify: Factorio 2.1 loaded {mod_zip_path.name} cleanly with exit=0.")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Package Factorio 2.1 AI Companion release zips.")
    parser.add_argument("--out-dir", default="dist", help="Output directory (default: dist)")
    parser.add_argument("--verify", action="store_true", help="Verify zipped mod with Factorio --dump-data")
    parser.add_argument("--factorio-bin", default=None, help="Path to factorio binary for --verify")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv or sys.argv[1:])
    out_dir = (REPO_ROOT / args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    mod_zip, mod_name, version = build_mod_zip(REPO_ROOT, out_dir)
    bundle_zip = build_complete_bundle_zip(REPO_ROOT, out_dir, mod_zip, version)

    print(f"Built mod zip:      {mod_zip} ({mod_zip.stat().st_size} bytes)")
    print(f"Built release zip:  {bundle_zip} ({bundle_zip.stat().st_size} bytes)")

    if args.verify:
        factorio_bin = resolve_factorio_bin(args.factorio_bin)
        verify_mod_zip_with_factorio(REPO_ROOT, mod_zip, mod_name, factorio_bin)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
