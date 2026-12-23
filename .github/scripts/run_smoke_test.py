#!/usr/bin/env python3
"""Run an isolated Zero-K skirmish smoke test (headless or Mesa llvmpipe / GL)."""

from __future__ import annotations

import argparse
import os
import platform
import re
try:
    import resource
except ImportError:  # Windows
    resource = None
import shutil
import subprocess
import sys
import time
from pathlib import Path

from check_infolog import check_infolog, load_allowlist, write_step_summary


MUTATOR_MODINFO_LUA = """return {
\tname = 'Zero-K CI Smoke',
\tdescription = 'Temporary CI smoke-test mutator',
\tshortname = 'ZK',
\tversion = '1',
\tmutator = '1',
\tgame = 'Zero-K',
\tshortGame = 'ZK',
\tmodtype = 1,
\tdepend = {
\t\t'Zero-K $VERSION',
\t},
}
"""

SMOKE_GADGET_LUA = """function gadget:GetInfo()
\treturn {
\t\tname    = "CI Smoke Exit",
\t\tdesc    = "Logs smoke-test readiness markers and exits cleanly at target frame",
\t\tauthor  = "Zero-K CI",
\t\tdate    = "2026",
\t\tlicense = "GNU GPL, v2 or later",
\t\tlayer   = 0,
\t\tenabled = true,
\t}
end

local modOptions = Spring.GetModOptions() or {}
local TARGET_FRAMES = tonumber(modOptions.ci_smoke_frames) or 150
local WAIT_FOR_LUAUI = (modOptions.ci_smoke_wait_luaui == "1")
local FALLBACK_FRAMES = TARGET_FRAMES + 90

if gadgetHandler:IsSyncedCode() then
\tlocal quitSent = false

\tfunction gadget:GameStart()
\t\tif UnitDefNames and UnitDefNames.unitdefs_failed_to_load then
\t\t\tSpring.Echo("[CI_SMOKE_FATAL] unitdefs_failed_to_load detected in LuaRules")
\t\t\tSendToUnsynced("CISmokeQuit", 0, 0)
\t\t\treturn
\t\tend
\t\tSpring.Echo(string.format(
\t\t\t"[CI_SMOKE_START] teams=%d units=%d targetFrames=%d waitLuaUI=%s",
\t\t\t#Spring.GetTeamList(), #Spring.GetAllUnits(), TARGET_FRAMES, tostring(WAIT_FOR_LUAUI)
\t\t))
\tend

\tfunction gadget:GameFrame(f)
\t\tif quitSent then
\t\t\treturn
\t\tend
\t\tlocal limit = WAIT_FOR_LUAUI and FALLBACK_FRAMES or TARGET_FRAMES
\t\tif f >= limit then
\t\t\tquitSent = true
\t\t\tlocal units = #Spring.GetAllUnits()
\t\t\tif WAIT_FOR_LUAUI then
\t\t\t\tSpring.Echo(string.format("[CI_SMOKE_FALLBACK_QUIT] frame=%d units=%d", f, units))
\t\t\telse
\t\t\t\tSpring.Echo(string.format("[CI_SMOKE_OK] frame=%d units=%d", f, units))
\t\t\tend
\t\t\tSendToUnsynced("CISmokeQuit", f, units)
\t\tend
\tend
else
\tfunction gadget:Initialize()
\t\tgadgetHandler:AddSyncAction("CISmokeQuit", function()
\t\t\tSpring.SendCommands("quitforce")
\t\tend)
\tend

\tfunction gadget:Shutdown()
\t\tgadgetHandler:RemoveSyncAction("CISmokeQuit")
\tend
end
"""

SMOKE_WIDGET_LUA = """function widget:GetInfo()
\treturn {
\t\tname    = "CI Smoke UI Verifier",
\t\tdesc    = "Verifies LuaUI initialization and rendered frames during GL smoke test",
\t\tauthor  = "Zero-K CI",
\t\tdate    = "2026",
\t\tlicense = "GNU GPL, v2 or later",
\t\tlayer   = 999999,
\t\tenabled = true,
\t}
end

local modOptions = Spring.GetModOptions() or {}
local TARGET_FRAMES = tonumber(modOptions.ci_smoke_frames) or 30
local MIN_DRAW_FRAMES = 5

local drawFrames = 0
local uiOkLogged = false
local quitSent = false

function widget:Initialize()
\tSpring.Echo("[CI_SMOKE_LUAUI_INIT] targetFrames=" .. tostring(TARGET_FRAMES))
\tif UnitDefNames and UnitDefNames.unitdefs_failed_to_load then
\t\tSpring.Echo("[CI_SMOKE_FATAL] unitdefs_failed_to_load detected in LuaUI")
\t\tSpring.SendCommands("quitforce")
\t\treturn
\tend
\tif Spring.GetGameFrame() < 1 then
\t\tSpring.SendCommands("forcestart")
\tend
end

local function maybeFinish()
\tif quitSent or not uiOkLogged then
\t\treturn
\tend
\tlocal f = Spring.GetGameFrame()
\tif f >= TARGET_FRAMES then
\t\tquitSent = true
\t\tlocal units = #Spring.GetAllUnits()
\t\tSpring.Echo(string.format("[CI_SMOKE_OK] frame=%d units=%d drawFrames=%d", f, units, drawFrames))
\t\tSpring.SendCommands("quitforce")
\tend
end

function widget:DrawScreen()
\tdrawFrames = drawFrames + 1
\tlocal f = Spring.GetGameFrame()
\tif not uiOkLogged and drawFrames >= MIN_DRAW_FRAMES and f >= 1 then
\t\tuiOkLogged = true
\t\tlocal vsx, vsy = Spring.GetViewGeometry()
\t\tSpring.Echo(string.format("[CI_SMOKE_LUAUI_OK] drawFrames=%d simFrame=%d view=%dx%d", drawFrames, f, vsx or 0, vsy or 0))
\tend
\tmaybeFinish()
end

function widget:GameFrame()
\tmaybeFinish()
end
"""


def parse_ai_info(path: Path) -> tuple[str | None, str | None, str | None]:
    text = path.read_text(encoding="utf-8", errors="replace")

    def extract(key: str) -> str | None:
        m = re.search(
            rf"key\s*=\s*['\"]{re.escape(key)}['\"].*?value\s*=\s*['\"]([^'\"]+)['\"]",
            text,
            re.DOTALL,
        )
        return m.group(1) if m else None

    return extract("shortName"), extract("version"), extract("name")


def discover_circuit_ai(search_roots: list[Path]) -> tuple[str, str, str]:
    candidates: list[tuple[int, str, str, str]] = []
    for root in search_roots:
        skirmish_dir = root / "AI" / "Skirmish"
        if not skirmish_dir.is_dir():
            continue
        for info_file in sorted(skirmish_dir.glob("*/*/AIInfo.lua")):
            short_name, version, display_name = parse_ai_info(info_file)
            if not short_name or not version:
                continue
            lower = short_name.lower()
            if "circuit" not in lower:
                continue
            if short_name == "CircuitAI":
                prio = 0
            elif "novice" in lower:
                prio = 1
            elif "normal" in lower or "easy" in lower:
                prio = 2
            else:
                prio = 3
            candidates.append((prio, short_name, version, display_name or short_name))

    if not candidates:
        roots_str = ", ".join(str(r) for r in search_roots)
        raise RuntimeError(f"Could not find any CircuitAI AIInfo.lua under: {roots_str}")

    candidates.sort(key=lambda item: (item[0], item[1]))
    _, short_name, version, display_name = candidates[0]
    return short_name, version, display_name


def link_or_copy_dir(src: Path, dst: Path) -> None:
    src_resolved = src.resolve()
    if dst.exists() or dst.is_symlink():
        if dst.resolve() == src_resolved:
            return
        if dst.is_symlink() or dst.is_file():
            dst.unlink()
        else:
            shutil.rmtree(dst)
    dst.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.symlink(src_resolved, dst, target_is_directory=True)
    except OSError:
        if platform.system() == "Windows":
            subprocess.run(["cmd", "/c", "mklink", "/J", str(dst), str(src_resolved)], check=True)
        else:
            raise


def link_or_copy_file(src: Path, dst: Path) -> None:
    src_resolved = src.resolve()
    if dst.exists() or dst.is_symlink():
        if dst.resolve() == src_resolved:
            return
        dst.unlink()
    dst.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.symlink(src_resolved, dst)
    except OSError:
        shutil.copy2(src_resolved, dst)


def check_linux_ldd(engine_bin: Path, ai_roots: list[Path]) -> None:
    targets = [engine_bin]
    seen: set[Path] = set()
    for root in ai_roots:
        ai_root = root / "AI"
        if not ai_root.is_dir():
            continue
        for so in sorted(ai_root.rglob("*.so")):
            resolved = so.resolve()
            if resolved not in seen:
                seen.add(resolved)
                targets.append(so)

    failures: list[str] = []
    for target in targets:
        res = subprocess.run(["ldd", str(target)], capture_output=True, text=True, check=False)
        missing = [line.strip() for line in res.stdout.splitlines() if "not found" in line]
        if res.returncode != 0 or missing:
            failures.append(f"{target}: {missing or res.stderr.strip()}")
        else:
            print(f"ldd OK: {target}")

    if failures:
        print("ERROR: Missing shared library dependencies:", file=sys.stderr)
        for item in failures:
            print(f"  {item}", file=sys.stderr)
        raise SystemExit(1)


def resolve_engine_binary(engine_dir: Path, mode: str, explicit_bin: Path | None) -> Path:
    if explicit_bin is not None:
        if not explicit_bin.is_file():
            raise FileNotFoundError(f"Explicit spring binary not found: {explicit_bin}")
        return explicit_bin

    is_win = platform.system() == "Windows"
    if mode == "headless":
        names = ["spring-headless.exe", "spring.exe"] if is_win else ["spring-headless", "spring"]
    else:
        names = ["spring.exe"] if is_win else ["spring"]

    for name in names:
        candidate = engine_dir / name
        if candidate.is_file():
            return candidate
    raise FileNotFoundError(f"Could not find {names} in {engine_dir}")


def write_workspace_files(
    work_dir: Path,
    *,
    game_dir: Path,
    map_file: Path,
    map_name: str,
    mode: str,
    frames: int,
    ai1_short_name: str,
    ai1_version: str | None,
    ai2_short_name: str,
    ai2_version: str | None,
) -> tuple[Path, Path]:
    work_dir.mkdir(parents=True, exist_ok=True)
    infolog = work_dir / "infolog.txt"
    if infolog.exists():
        infolog.unlink()

    link_or_copy_dir(game_dir, work_dir / "games" / "zk.sdd")
    link_or_copy_file(map_file, work_dir / "maps" / map_file.name)

    mutator_dir = work_dir / "games" / "zk_ci_smoke.sdd"
    if mutator_dir.exists():
        shutil.rmtree(mutator_dir)
    (mutator_dir / "LuaRules" / "Gadgets").mkdir(parents=True, exist_ok=True)
    (mutator_dir / "modinfo.lua").write_text(MUTATOR_MODINFO_LUA, encoding="utf-8")
    (mutator_dir / "LuaRules" / "Gadgets" / "ci_smoke_exit.lua").write_text(
        SMOKE_GADGET_LUA, encoding="utf-8"
    )
    if mode == "gl":
        (mutator_dir / "LuaUI" / "Widgets").mkdir(parents=True, exist_ok=True)
        (mutator_dir / "LuaUI" / "Widgets" / "ci_smoke_ui.lua").write_text(
            SMOKE_WIDGET_LUA, encoding="utf-8"
        )

    cfg_lines = [
        "Sound = 0",
        "Fullscreen = 0",
        "WindowBorderless = 0",
        "XResolutionWindowed = 800",
        "YResolutionWindowed = 600",
        "HangTimeout = 30",
        "UseLuaMemPools = 0",
    ]
    if mode == "gl":
        cfg_lines.extend([
            "AllowDeferredMapRendering = 1",
            "AllowDeferredModelRendering = 1",
            "Shadows = 1",
            "DebugGL = 1",
            "DebugGLStacktraces = 0",
            "ShowFPS = 1",
        ])
    cfg_path = work_dir / "springsettings.cfg"
    cfg_path.write_text("\n".join(cfg_lines) + "\n", encoding="utf-8")

    v1 = f" Version={ai1_version};" if ai1_version else ""
    v2 = f" Version={ai2_version};" if ai2_version else ""
    wait_luaui = "1" if mode == "gl" else "0"
    script_text = f"""[GAME]
{{
\tMapname={map_name};
\tGametype=Zero-K CI Smoke 1;
\tStartPosType=0;
\tIsHost=1;
\tMyPlayerName=CISpectator;
\t[PLAYER0] {{ Name=CISpectator; Spectator=1; }}
\t[AI0] {{ Name=Bot1; ShortName={ai1_short_name};{v1} Team=0; Host=0; }}
\t[AI1] {{ Name=Bot2; ShortName={ai2_short_name};{v2} Team=1; Host=0; }}
\t[TEAM0] {{ TeamLeader=0; AllyTeam=0; RGBColor=0.2 0.8 0.2; }}
\t[TEAM1] {{ TeamLeader=0; AllyTeam=1; RGBColor=0.8 0.2 0.2; }}
\t[ALLYTEAM0] {{ NumAllies=0; }}
\t[ALLYTEAM1] {{ NumAllies=0; }}
\t[MODOPTIONS]
\t{{
\t\tci_smoke_frames={frames};
\t\tci_smoke_wait_luaui={wait_luaui};
\t}}
}}
"""
    script_path = work_dir / "script.txt"
    script_path.write_text(script_text, encoding="utf-8")
    return cfg_path, script_path


def run_engine(
    cmd: list[str],
    *,
    env: dict[str, str],
    timeout_sec: int,
    infolog: Path,
    allow_shutdown_hang_after_ok: bool,
) -> tuple[int, bool]:
    print("Running:", " ".join(cmd))
    preexec = None
    if resource is not None and platform.system() == "Linux":
        # Ensure RLIMIT_CORE=0 so Recoil's Linux CrashHandler installs its
        # libunwind SIGSEGV handler instead of skipping it when core dumps are enabled.
        def _disable_core_dumps() -> None:
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        preexec = _disable_core_dumps

    proc = subprocess.Popen(cmd, env=env, preexec_fn=preexec)
    deadline = time.monotonic() + timeout_sec
    ok_seen_at: float | None = None
    forced_after_ok = False

    while True:
        rc = proc.poll()
        if rc is not None:
            return rc, forced_after_ok

        now = time.monotonic()
        if allow_shutdown_hang_after_ok and infolog.is_file():
            text = infolog.read_text(encoding="utf-8", errors="replace")
            if "[CI_SMOKE_OK]" in text:
                if ok_seen_at is None:
                    ok_seen_at = now
                elif now - ok_seen_at >= 5.0:
                    print("NOTE: [CI_SMOKE_OK] observed and process lingered 5s during shutdown; terminating.")
                    proc.kill()
                    proc.wait(timeout=10)
                    return 0, True

        if now >= deadline:
            print(f"ERROR: Engine timed out after {timeout_sec}s; killing process.", file=sys.stderr)
            proc.kill()
            proc.wait(timeout=10)
            return 124, False

        time.sleep(0.5)


def main() -> int:
    parser = argparse.ArgumentParser(description="Run an isolated Zero-K CI smoke test.")
    parser.add_argument("--game-dir", type=Path, required=True, help="Zero-K repo directory")
    parser.add_argument("--engine-dir", type=Path, required=True, help="Directory with engine binary + AI/")
    parser.add_argument("--spring-bin", type=Path, default=None, help="Optional explicit spring binary path")
    parser.add_argument("--extra-data-dir", type=Path, action="append", default=[], help="Extra read-only data dirs")
    parser.add_argument("--map-file", type=Path, required=True, help="Path to map .sd7/.sdz")
    parser.add_argument("--map-name", default="Fairyland 1.31", help="Map name for script.txt")
    parser.add_argument("--work-dir", type=Path, required=True, help="Isolated writable data directory")
    parser.add_argument("--mode", choices=("headless", "gl"), default="headless")
    parser.add_argument("--frames", type=int, default=None, help="Sim frames before quit (default: 150 headless, 30 gl)")
    parser.add_argument("--timeout", type=int, default=None, help="Timeout in seconds (default: 180 headless, 240 gl)")
    parser.add_argument("--ai", default="auto", help="Bot1 AI: 'auto' for bundled CircuitAI, or ShortName[:Version]")
    parser.add_argument("--ai2", default=None, help="Optional Bot2 AI: ShortName[:Version] (default: same as --ai)")
    parser.add_argument("--xvfb", action="store_true", help="Run under xvfb-run + Mesa llvmpipe (Linux GL CI)")
    parser.add_argument("--check-ldd", action="store_true", help="Verify shared library linkage on Linux")
    parser.add_argument(
        "--allow-shutdown-hang-after-ok",
        action="store_true",
        help="Allow killing engine if it hangs during shutdown after logging [CI_SMOKE_OK] (macOS Zink workaround)",
    )
    parser.add_argument("--allowlist", type=Path, default=None, help="Optional infolog allowlist file")
    parser.add_argument("--summary-title", default=None, help="GitHub Step Summary heading")
    args = parser.parse_args()

    frames = args.frames if args.frames is not None else (150 if args.mode == "headless" else 30)
    timeout_sec = args.timeout if args.timeout is not None else (180 if args.mode == "headless" else 240)

    engine_dir = args.engine_dir.resolve()
    work_dir = args.work_dir.resolve()
    extra_dirs = [p.resolve() for p in args.extra_data_dir]

    engine_bin = resolve_engine_binary(engine_dir, args.mode, args.spring_bin)
    if args.check_ldd and platform.system() == "Linux":
        check_linux_ldd(engine_bin, [engine_dir, *extra_dirs])

    def parse_ai_spec(spec: str) -> tuple[str, str | None, str]:
        if spec == "auto":
            short_name, ver, disp = discover_circuit_ai([engine_dir, *extra_dirs])
            print(f"Discovered Skirmish AI: shortName={short_name} version={ver} name={disp}")
            return short_name, ver, disp
        if ":" in spec:
            short_name, ver = spec.split(":", 1)
            return short_name, ver, short_name
        return spec, None, spec

    ai1_short, ai1_ver, ai1_display = parse_ai_spec(args.ai)
    ai2_short, ai2_ver, ai2_display = parse_ai_spec(args.ai2) if args.ai2 else (ai1_short, ai1_ver, ai1_display)
    ai_label = ai1_display if ai1_display == ai2_display else f"{ai1_display} vs {ai2_display}"

    cfg_path, script_path = write_workspace_files(
        work_dir,
        game_dir=args.game_dir.resolve(),
        map_file=args.map_file.resolve(),
        map_name=args.map_name,
        mode=args.mode,
        frames=frames,
        ai1_short_name=ai1_short,
        ai1_version=ai1_ver,
        ai2_short_name=ai2_short,
        ai2_version=ai2_ver,
    )

    data_dirs = [str(work_dir), str(engine_dir), *(str(p) for p in extra_dirs)]
    env = os.environ.copy()
    env["SPRING_DATADIR"] = os.pathsep.join(data_dirs)
    env["ALSOFT_DRIVERS"] = "null"

    spring_cmd = [
        str(engine_bin),
        "--isolation",
        "--isolation-dir",
        str(engine_dir),
        "--only-local",
        "--config",
        str(cfg_path),
        "--write-dir",
        str(work_dir),
        str(script_path),
    ]
    if platform.system() == "Darwin" and "headless" not in engine_bin.name:
        spring_cmd.insert(1, "--background-window")

    if args.xvfb:
        env["LIBGL_ALWAYS_SOFTWARE"] = "1"
        cmd = [
            "xvfb-run",
            "--auto-servernum",
            "--server-args=-screen 0 800x600x24",
            *spring_cmd,
        ]
    else:
        cmd = spring_cmd

    infolog = work_dir / "infolog.txt"
    rc, _ = run_engine(
        cmd,
        env=env,
        timeout_sec=timeout_sec,
        infolog=infolog,
        allow_shutdown_hang_after_ok=args.allow_shutdown_hang_after_ok,
    )

    required = ["[CI_SMOKE_OK]"]
    if args.mode == "gl":
        required.append("[CI_SMOKE_LUAUI_OK]")
    if "circuit" in ai1_short.lower() or "circuit" in ai2_short.lower():
        required.append("AngelScript Rules!")

    summary_title = args.summary_title or f"Zero-K Smoke Test ({platform.system()} / {args.mode} / {ai_label})"

    if not infolog.is_file():
        print(f"ERROR: Engine exited with code {rc} and produced no infolog.txt at {infolog}", file=sys.stderr)
        return rc or 1

    lines = infolog.read_text(encoding="utf-8", errors="replace").splitlines()
    allowlist = load_allowlist(args.allowlist)
    missing, findings = check_infolog(
        lines,
        mode=args.mode,
        require_sentinels=required,
        allowlist=allowlist,
    )
    write_step_summary(summary_title, infolog, missing, findings, lines)

    failed = rc != 0 or bool(missing) or bool(findings)
    if failed:
        print(f"FAIL: engine exit={rc}, missing={missing}, findings={len(findings)}", file=sys.stderr)
        for token in missing:
            print(f"  MISSING required marker: {token}", file=sys.stderr)
        for f in findings[:50]:
            print(f"  L{f.line_no} [{f.rule}] {f.line}", file=sys.stderr)
        print("--- infolog tail (last 40 lines) ---", file=sys.stderr)
        for line in lines[-40:]:
            print(f"  {line}", file=sys.stderr)
        return 1

    print(f"PASS: engine exit=0, {len(lines)} infolog lines, markers={required}, 0 fatal findings")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
