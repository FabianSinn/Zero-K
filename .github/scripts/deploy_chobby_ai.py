#!/usr/bin/env python3
"""Deploy Zero-K's Chobby-bundled Skirmish AIs from configversions.json.

Replicates PlasmaDownloader.ConfigVersions.DeployAndResetConfigs for AI/Skirmish/*
so CI tests the exact pre-built CircuitAI binaries and configs that Steam/Chobby
players actually launch (e.g. 1052188CircuitAINovice64 / 1052188CircuitAIBrutal64).
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import shutil
import stat
import sys
from pathlib import Path


AI_PREFIX_REL = Path("LuaMenu/configs/gameConfig/zk/aiPrefixFunc.lua")
CONFIG_VERSIONS_REL = Path("LuaMenu/configs/gameConfig/zk/defaultSettings/configversions.json")


def detect_platform() -> str:
    sys_name = platform.system()
    if sys_name == "Windows":
        return "win64"
    if sys_name == "Linux":
        return "linux64"
    return sys_name.lower()


def detect_active_prefix(chobby_dir: Path) -> str:
    prefix_file = chobby_dir / AI_PREFIX_REL
    if not prefix_file.is_file():
        raise FileNotFoundError(f"Chobby aiPrefixFunc.lua not found: {prefix_file}")
    text = prefix_file.read_text(encoding="utf-8", errors="replace")
    m = re.search(r'return\s+["\']([^"\']+)["\']', text)
    if not m:
        raise RuntimeError(f"Could not parse active AI prefix from {prefix_file}")
    return m.group(1)


def deploy_chobby_ais(
    chobby_dir: Path,
    dest_dir: Path,
    *,
    target_platform: str,
    prefix: str,
    ai_names: list[str] | None,
) -> list[str]:
    manifest_path = chobby_dir / CONFIG_VERSIONS_REL
    if not manifest_path.is_file():
        raise FileNotFoundError(f"Chobby configversions.json not found: {manifest_path}")

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    versions = manifest.get("Versions", [])

    # Deduplicate by TargetPath, keeping the highest VersionNumber (matching ConfigVersions.cs).
    selected: dict[str, dict] = {}
    for entry in versions:
        entry_plat = entry.get("Platform")
        if entry_plat and entry_plat != target_platform:
            continue
        target_rel = (entry.get("TargetPath") or "").replace("\\", "/")
        if not target_rel.startswith(f"AI/Skirmish/{prefix}"):
            continue

        parts = target_rel.split("/")
        if len(parts) < 4:
            continue
        ai_folder = parts[2]
        if ai_names and ai_folder not in ai_names:
            continue

        # Skip wrong-OS native binaries so ldd / staging stays clean.
        if target_platform == "linux64" and target_rel.endswith(".dll"):
            continue
        if target_platform == "win64" and target_rel.endswith(".so"):
            continue

        prev = selected.get(target_rel)
        if prev is None or int(entry.get("VersionNumber", 0)) >= int(prev.get("VersionNumber", 0)):
            selected[target_rel] = entry

    if not selected:
        raise RuntimeError(
            f"No AI/Skirmish/{prefix}* entries matched platform={target_platform!r} in {manifest_path}"
        )

    deployed_ais: set[str] = set()
    copied = 0
    for target_rel, entry in sorted(selected.items()):
        src_rel = (entry.get("SourcePath") or "").replace("\\", "/")
        src = chobby_dir / src_rel
        if not src.is_file():
            raise FileNotFoundError(f"Missing Chobby AI source file: {src} (for {target_rel})")
        dst = dest_dir / target_rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
        if dst.suffix == ".so" and os.name != "nt":
            dst.chmod(dst.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        deployed_ais.add(target_rel.split("/")[2])
        copied += 1

    print(
        f"Deployed {copied} files for {len(deployed_ais)} Chobby AI(s) "
        f"(prefix={prefix}, platform={target_platform}): {', '.join(sorted(deployed_ais))}"
    )
    return sorted(deployed_ais)


def main() -> int:
    parser = argparse.ArgumentParser(description="Deploy Chobby Skirmish AIs from configversions.json.")
    parser.add_argument("--chobby-dir", type=Path, required=True, help="Path to ZeroK-RTS/Chobby checkout")
    parser.add_argument("--dest-dir", type=Path, required=True, help="Output data dir (creates AI/Skirmish/...)")
    parser.add_argument("--platform", default=None, help="Target platform (linux64/win64; default: auto)")
    parser.add_argument("--prefix", default=None, help="AI prefix override (default: parsed from aiPrefixFunc.lua)")
    parser.add_argument(
        "--ai-name",
        action="append",
        default=[],
        help="Optional exact AI folder name(s) to deploy (repeatable; default: all for prefix)",
    )
    parser.add_argument("--github-output", action="store_true", help="Write resolved AI names to GITHUB_OUTPUT")
    args = parser.parse_args()

    chobby_dir = args.chobby_dir.resolve()
    dest_dir = args.dest_dir.resolve()
    target_platform = args.platform or detect_platform()
    prefix = args.prefix or detect_active_prefix(chobby_dir)

    deployed = deploy_chobby_ais(
        chobby_dir,
        dest_dir,
        target_platform=target_platform,
        prefix=prefix,
        ai_names=args.ai_name or None,
    )

    novice = next((n for n in deployed if "Novice" in n), deployed[0])
    brutal = next((n for n in deployed if "Brutal" in n), deployed[-1])
    print(f"Resolved Chobby AIs: novice={novice}:stable brutal={brutal}:stable")

    if args.github_output:
        gh_out = os.environ.get("GITHUB_OUTPUT")
        if gh_out:
            with open(gh_out, "a", encoding="utf-8") as fh:
                fh.write(f"chobby_prefix={prefix}\n")
                fh.write(f"chobby_novice_ai={novice}:stable\n")
                fh.write(f"chobby_brutal_ai={brutal}:stable\n")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
