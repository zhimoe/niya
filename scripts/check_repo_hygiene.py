"""Check repository registration, module edges and worker teardown conventions."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src" / "niya"
CI = (ROOT / ".github/workflows/ci.yml").read_text()
DOC = (ROOT / "docs/architecture/README.md").read_text()
MODULES = {p.stem: p.read_text() for p in SRC.glob("*.nim")}
errors = []


def check(condition, message):
    if not condition:
        errors.append(message)


def imports(text):
    pattern = r"(?:import|from|include)\s+\.{1,2}/(?:src/)?(?:niya/)?(\[[^\]]+\]|\w+)"
    return {name for group in re.findall(pattern, text)
            for name in re.findall(r"\w+", group) if name in MODULES}


entries = ["src/niya.nim", "src/niya/sdk.nim", "examples/embed_niya.nim", "tests/test_all.nim"]
pending = ["sdk"]
for entry in entries:
    check("--styleCheck:error " + entry in CI, "Missing CI style check for " + entry)
    pending.extend(imports((ROOT / entry).read_text()))
visited = set()
while pending:
    name = pending.pop()
    if name not in visited:
        visited.add(name)
        pending.extend(imports(MODULES[name]) - visited)

# Synchronous threads have no dispatcher. Revisit this list when adding I/O.
sync_threads = {"runTask", "readRpcInput", "feedInput", "reportInBackground",
                "runFetchWorker", "manageAgent", "browserHttpWorker"}
for name, text in MODULES.items():
    check(name in visited, f"{name} is unreachable from lint entry points")
    check(f"`src/niya/{name}.nim`" in DOC, f"Missing module documentation for {name}")
    deps = imports(text)
    if name in {"agent", "browser", "config", "mcp", "mcp_oauth", "provider", "sdk", "tools", "serve", "rpc"}:
        check(not deps & {"tui", "tui_dock", "viewport", "terminal_io"}, f"{name} imports UI")
    if name in {"tools", "web_fetch", "mcp", "mcp_oauth"}:
        check("provider" not in deps, f"{name} imports the provider registry")
    if name == "remote":
        check(not deps & {"agent", "tools", "tui"}, "Remote client imports local entry points")
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if re.search(r"\.((terminate)|(kill))\(", line):
            # killProcessTree callers reap after draining process pipes.
            if name != "process_io":
                check("waitForExit(timeout" in "\n".join(lines[i+1:i+7]), f"{name}:{i+1} must reap child")
        match = re.match(r"( *)proc (\w+)\*?\(.*\{\.thread\b", line)
        if match:
            indent, proc = match.groups()
            body = []
            for row in lines[i+1:]:
                if row.strip() and not row.startswith(indent + " "):
                    break
                body.append(row)
            body = "\n".join(body)
            if proc not in sync_threads or re.search(r"\b(waitFor|asyncCheck|markThreadUsedAsyncDispatcher)\b", body):
                check("cleanupThreadAsyncDispatcher()" in body, f"{proc} needs dispatcher teardown")

tests = ROOT / "tests"
suite = (tests / "test_all.nim").read_text()
for file in tests.glob("test_*.nim"):
    if file.stem != "test_all":
        check("include ./" + file.stem in suite, f"Unregistered suite {file.name}")
registration = CI + (tests / "test_cli_e2e.nim").read_text()
for file in tests.glob("check_*.py"):
    if file.stem not in {"check_rex_program_status", "check_pi_web_access"}:
        check(file.name in registration, f"Unregistered regression {file.name}")
doctor = MODULES["doctor"]
bash = set(re.search(r'const subcmds = "([^"]+)"', doctor)[1].split())
zsh = set(re.findall(r"^    '([a-z]+):", doctor, re.M))
fish = set(re.findall(r'__fish_use_subcommand" -a "(\w+)"', doctor))
check(bash == zsh == fish and {"acp", "rpc", "connect", "login"} <= bash,
      f"Completion drift in {sorted((bash | zsh | fish) - (bash & zsh & fish))}")
check(doctor.count("login logout check status") >= 3, "Missing auth status completion")
if errors:
    sys.exit("\n".join(errors))
print(f"Repository hygiene OK ({len(visited)} modules)")
