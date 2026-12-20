#!/usr/bin/env bash
# Check the tracked source tree with the pinned type checkers.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

# Python handles NUL-delimited Git paths and diagnostic reconciliation without
# depending on jq, GNU utilities, or Bash versions newer than macOS ships.
python3 - <<'PY'
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections import Counter
from datetime import date, datetime, timezone
from pathlib import Path

root = Path.cwd()
findings = Counter()


def run(command, cwd=None):
    return subprocess.run(command, cwd=cwd, capture_output=True, text=True, check=False)


def pinned_tool(name, version):
    binary = root / "node_modules" / ".bin" / name
    if not binary.is_file():
        raise RuntimeError(f"{name} is missing. Run npm ci in the repository root.")
    command = [str(binary)]
    result = run([*command, "--version"])
    prefix = "Version"
    if result.returncode or result.stdout.split()[:2] != [prefix, version]:
        raise RuntimeError(
            f"Expected {name} {version}; version check returned "
            f"{result.stdout.strip()} {result.stderr.strip()}"
        )
    return command


def tracked_sources():
    result = subprocess.run(
        ["git", "ls-files", "--cached", "-z"], capture_output=True, check=True
    )
    javascript = []
    for filename in sorted(set(os.fsdecode(result.stdout).split("\0")) - {""}):
        if "node_modules" in Path(filename).parts:
            continue  # Installed or vendored Node dependencies.
        path = Path(filename)
        if path.suffix in {".js", ".mjs", ".cjs", ".ts"}:
            javascript.append(filename)
    return javascript


def diagnostic(tool, filename, code, line, message, paths, source_root=root):
    filename = (source_root / filename).resolve().relative_to(source_root).as_posix()
    if filename not in paths:
        raise RuntimeError(
            f"{tool} reported a diagnostic outside its tracked inputs: {filename}"
        )
    findings[tool, filename, code] += 1
    print(f"{tool}: {filename}:{line}: {code}: {message}")


def check_status(tool, result, count, error_statuses):
    if result.stderr:
        raise RuntimeError(f"{tool} failed to run: {result.stderr}")
    if result.returncode not in (0, *error_statuses):
        raise RuntimeError(
            f"{tool} failed to run (exit {result.returncode}): {result.stdout}"
        )
    if bool(result.returncode) != bool(count):
        raise RuntimeError(f"{tool} exit status disagrees with its diagnostic count")


def check_tsc(command, paths):
    # A build creates ignored files that tracked modules import. TypeScript
    # follows those imports even with an explicit files list. Use only the
    # tracked checkout contents so a previous build cannot change diagnostics.
    with tempfile.TemporaryDirectory(prefix="typecheck-source-") as directory:
        source_root = Path(directory).resolve()
        result = subprocess.run(
            ["git", "ls-files", "--cached", "-z"], capture_output=True, check=True
        )
        files = set(os.fsdecode(result.stdout).split("\0")) - {""}
        files.add("tsconfig.json")
        for filename in sorted(files):
            if "node_modules" in Path(filename).parts:
                continue
            destination = source_root / filename
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(root / filename, destination, follow_symlinks=False)
        (source_root / "node_modules").symlink_to(root / "node_modules", target_is_directory=True)
        if (root / "lint/node_modules").is_dir():
            (source_root / "lint/node_modules").symlink_to(
                root / "lint/node_modules", target_is_directory=True
            )
        check_tsc_sources(command, paths, source_root)


def check_tsc_sources(command, paths, source_root):
    if not paths:
        print("tsc: 0 files")
        return
    # Inherit the root configuration and give tsc the exact Git file list.
    # A glob alone could also pick up untracked local files.
    with tempfile.TemporaryDirectory(prefix=".typecheck-", dir=source_root) as directory:
        config = Path(directory) / "tsconfig.json"
        config.write_text(
            json.dumps(
                {
                    "extends": "../tsconfig.json",
                    "files": [f"../{filename}" for filename in paths],
                    "include": [],
                }
            )
        )
        result = run(
            [
                *command,
                "--noEmit",
                "-p",
                str(config),
                "--pretty",
                "false",
                "--listFiles",
            ],
            cwd=source_root,
        )
    count = 0
    checked = set()
    for line in result.stdout.splitlines():
        match = re.fullmatch(r"(.+)\((\d+),\d+\): error (TS[0-9]{4,5}): (.*)", line)
        if match:
            filename, number, code, message = match.groups()
            diagnostic("tsc", filename, code, number, message, paths, source_root)
            count += 1
        elif Path(line).is_absolute() and Path(line).is_file():
            checked.add(Path(line).resolve())
        elif count and line.startswith("  "):
            continue  # Continuation of a multiline type diagnostic.
        else:
            raise RuntimeError(f"Unrecognised tsc output: {line}")
    check_status("tsc", result, count, (1, 2))
    missing = {source_root / filename for filename in paths} - checked
    if missing:
        raise RuntimeError(
            f"tsc did not check tracked files: {sorted(str(f) for f in missing)}"
        )
    print(f"tsc: {len(paths)} files, {count} errors")


def reconcile_baseline(javascript):
    entries = json.loads(Path("typecheck-baseline.json").read_text())
    if not isinstance(entries, list):
        raise TypeError("typecheck-baseline.json must contain a list of entries")
    sources = {"tsc": set(javascript)}
    codes = {"tsc": r"TS[0-9]{4,5}"}
    today = datetime.now(timezone.utc).date()
    expected = Counter()
    failed = False
    for entry in entries:
        if not isinstance(entry, dict) or set(entry) != {
            "tool",
            "file",
            "code",
            "count",
            "reason",
            "issue",
            "expires",
        }:
            raise ValueError(f"Invalid baseline entry: {entry}")
        tool, filename, code = (entry[field] for field in ("tool", "file", "code"))
        key = (tool, filename, code)
        count = entry["count"]
        expiry = date.fromisoformat(entry["expires"])
        if (
            tool not in sources
            or filename not in sources[tool]
            or not re.fullmatch(codes[tool], code)
            or type(count) is not int
            or count <= 0
            or not entry["reason"].strip()
            or not re.fullmatch(
                r"[A-Za-z0-9-]+/[A-Za-z0-9_.-]+#[1-9]\d*", entry["issue"]
            )
            or expiry.isoformat() != entry["expires"]
            or expiry > date(2027, 3, 31)
            or key in expected
        ):
            raise ValueError(f"Invalid or duplicate baseline entry: {entry}")
        expected[key] = count
        if today > expiry:
            print(
                f"Expired baseline: {tool} {filename} {code} ({expiry})",
                file=sys.stderr,
            )
            failed = True
    for key in sorted(findings.keys() | expected.keys()):
        actual, allowed = findings[key], expected[key]
        if actual > allowed:
            print(
                f"Unbaselined error: {' '.join(key)} (found {actual}, baseline {allowed})",
                file=sys.stderr,
            )
            failed = True
        elif actual < allowed:
            print(
                f"Stale baseline: {' '.join(key)} (found {actual}, baseline {allowed})",
                file=sys.stderr,
            )
            failed = True
    print(f"Baseline: {len(expected)} entries, {sum(expected.values())} allowed errors")
    return not failed


def main():
    tsc = pinned_tool("tsc", "7.1.2")
    javascript = tracked_sources()
    check_tsc(tsc, javascript)
    if reconcile_baseline(javascript):
        print("Type check: PASS")
        return 0
    print("Type check: FAIL", file=sys.stderr)
    return 1


try:
    sys.exit(main())
except (
    OSError,
    subprocess.CalledProcessError,
    RuntimeError,
    ValueError,
    KeyError,
    TypeError,
    AttributeError,
) as exc:
    print(f"Type check: FAIL: {exc}", file=sys.stderr)
    sys.exit(1)
PY
