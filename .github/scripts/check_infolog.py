#!/usr/bin/env python3
"""Validate a Spring/Recoil infolog.txt produced by the Zero-K CI smoke test."""

from __future__ import annotations

import argparse
import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Finding:
    rule: str
    line_no: int
    line: str


COMMON_FATAL_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("crash_handler", re.compile(r"\[CrashHandler\]\s*(?:Error|Fatal):")),
    ("segfault", re.compile(r"Segmentation fault|SIGSEGV", re.IGNORECASE)),
    ("access_violation", re.compile(r"Access violation|0xc0000005", re.IGNORECASE)),
    ("skirmish_ai_stacktrace", re.compile(r"This stacktrace indicates a problem")),
    ("engine_exception", re.compile(r"Error:\s+Exception:")),
    ("fatal_exit_spring", re.compile(r"Fatal:\s+\[ExitSpringProcess\]")),
    ("watchdog_hang", re.compile(r"\[WatchDog\].*Hang detection triggered")),
    ("unitdefs_load_error", re.compile(r"UNIT DEFS LOADING ERROR|unitdefs_failed_to_load")),
    ("archive_load_error", re.compile(r"Error:\s+(?:Failed to load archive|Incorrect/Missing content|Archive .* not found)")),
    ("skirmish_ai_missing", re.compile(r"(?:Failed to load|Couldn't find|Missing)\s+Skirmish\s*AI", re.IGNORECASE)),
    ("skirmish_ai_error", re.compile(r"Skirmish AI <[^>]+>:\s*(?:Error|ERROR|Fatal|FATAL|Exception)\b")),
    ("smoke_fatal", re.compile(r"\[CI_SMOKE_FATAL\]")),
    ("luarules_callin_error", re.compile(r"LuaRules::RunCallIn: error")),
    ("luagaia_callin_error", re.compile(r"LuaGaia::RunCallIn: error")),
    ("luarules_load_failed", re.compile(r"Loading LuaRules failed|Failed to load:.*LuaRules")),
    ("gadget_removed", re.compile(r"Removed gadget:")),
]

GL_FATAL_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("luaui_callin_error", re.compile(r"LuaUI::RunCallIn: error")),
    ("luaui_load_failed", re.compile(r"Loading LuaUI failed|Failed to load:.*LuaUI")),
    ("widget_callin_error", re.compile(r"Error in (?:Initialize|Shutdown|Update|GameFrame|Draw\w*)\(\)")),
    ("widget_removed", re.compile(r"Removed widget:")),
    ("gl_out_of_memory", re.compile(r"GL_OUT_OF_MEMORY")),
    ("luashader_error", re.compile(r"LuaShader:\s*\[[^\]]+\]\s*shader error\(s\):")),
    ("luashader_recompile_failed", re.compile(r"recompiled in .*success,\s*false\b")),
    ("shader_compile_error", re.compile(r"Failed to compile shader|\[Shader::CompileObject\].*Error|Error compiling .*shader|\[BloomShader::Initialize\].*compilation failed|Deferred Rendering Widget:.*failed to compile", re.IGNORECASE)),
    ("shader_link_error", re.compile(r"Error linking shader|Shader link error|glLinkProgram.*failed", re.IGNORECASE)),
    ("lups_shader_error", re.compile(r"LUPS->.*\b(?:error|failed)\b", re.IGNORECASE)),
]


def load_allowlist(path: Path | None) -> list[re.Pattern[str]]:
    if path is None or not path.exists():
        return []
    patterns: list[re.Pattern[str]] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        patterns.append(re.compile(line))
    return patterns


def check_infolog(
    lines: list[str],
    *,
    mode: str,
    require_sentinels: list[str],
    allowlist: list[re.Pattern[str]],
) -> tuple[list[str], list[Finding]]:
    missing: list[str] = []
    for token in require_sentinels:
        if not any(token in line for line in lines):
            missing.append(token)

    patterns = list(COMMON_FATAL_PATTERNS)
    if mode == "gl":
        patterns.extend(GL_FATAL_PATTERNS)

    findings: list[Finding] = []
    for idx, line in enumerate(lines, start=1):
        if any(ap.search(line) for ap in allowlist):
            continue
        for rule, rx in patterns:
            if rx.search(line):
                findings.append(Finding(rule=rule, line_no=idx, line=line))
                break

    return missing, findings


def write_step_summary(
    title: str,
    infolog_path: Path,
    missing: list[str],
    findings: list[Finding],
    lines: list[str],
) -> None:
    summary_file = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_file:
        return
    out: list[str] = [f"### {title}", ""]
    if not missing and not findings:
        out.append(f"Passed (`{infolog_path.name}`, {len(lines)} lines).")
    else:
        if missing:
            out.append("**Missing required markers:**")
            for token in missing:
                out.append(f"- `{token}`")
            out.append("")
        if findings:
            out.append(f"**Fatal log findings ({len(findings)}):**")
            out.append("```")
            for f in findings[:40]:
                out.append(f"L{f.line_no} [{f.rule}] {f.line}")
            if len(findings) > 40:
                out.append(f"... ({len(findings) - 40} more)")
            out.append("```")
            out.append("")
        out.append("**Tail of infolog.txt:**")
        out.append("```")
        out.extend(lines[-30:])
        out.append("```")
    out.append("")
    with open(summary_file, "a", encoding="utf-8") as fh:
        fh.write("\n".join(out) + "\n")


def main() -> int:
    parser = argparse.ArgumentParser(description="Check Spring/Recoil infolog.txt for smoke-test pass/fail.")
    parser.add_argument("infolog", type=Path, help="Path to infolog.txt")
    parser.add_argument("--mode", choices=("headless", "gl"), default="headless")
    parser.add_argument("--require", action="append", default=[], help="Required substring (repeatable)")
    parser.add_argument("--allowlist", type=Path, default=None, help="Optional regex allowlist file")
    parser.add_argument("--summary-title", default="Smoke Test Log Check")
    args = parser.parse_args()

    if not args.infolog.is_file():
        print(f"ERROR: infolog not found: {args.infolog}", file=sys.stderr)
        return 1

    lines = args.infolog.read_text(encoding="utf-8", errors="replace").splitlines()
    required = list(args.require)
    if not required:
        required = ["[CI_SMOKE_OK]"]
        if args.mode == "gl":
            required.append("[CI_SMOKE_LUAUI_OK]")

    allowlist = load_allowlist(args.allowlist)
    missing, findings = check_infolog(
        lines,
        mode=args.mode,
        require_sentinels=required,
        allowlist=allowlist,
    )
    write_step_summary(args.summary_title, args.infolog, missing, findings, lines)

    if missing or findings:
        print(f"FAIL: {args.infolog} ({len(lines)} lines)", file=sys.stderr)
        for token in missing:
            print(f"  MISSING required marker: {token}", file=sys.stderr)
        for f in findings[:50]:
            print(f"  L{f.line_no} [{f.rule}] {f.line}", file=sys.stderr)
        if len(findings) > 50:
            print(f"  ... ({len(findings) - 50} more findings)", file=sys.stderr)
        print("--- infolog tail (last 40 lines) ---", file=sys.stderr)
        for line in lines[-40:]:
            print(f"  {line}", file=sys.stderr)
        return 1

    print(f"PASS: {args.infolog} ({len(lines)} lines, all {len(required)} required markers found, 0 fatal findings)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
