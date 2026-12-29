"""Run the CLI with a disposable home and conflicting legacy settings."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="niya-home-") as directory:
        home = Path(directory).resolve()
        workspace = home / "workspace"
        workspace.mkdir()
        legacy = home / ".pi" / "agent"
        legacy.mkdir(parents=True)
        original = '{"legacy":{"type":"api_key","key":"old-value"}}'
        (legacy / "auth.json").write_text(original, encoding="utf-8")
        env = dict(os.environ, HOME=str(home), USERPROFILE=str(home),
                   PI_CODING_AGENT_DIR=str(legacy),
                   PI_CODING_AGENT_SESSION_DIR=str(legacy / "sessions"))
        for key in ("NIYA_AGENT_DIR", "NIYA_SESSION_DIR", "LEGACY_API_KEY"):
            env.pop(key, None)

        def run(*args, data="", status=0):
            result = subprocess.run([str(binary), *args], cwd=workspace, env=env,
                                    input=data, capture_output=True, text=True, timeout=15)
            assert result.returncode == status, (args, result.returncode, result.stderr)
            assert "old-value" not in result.stdout + result.stderr
            assert "new-value" not in result.stdout + result.stderr
            return result.stdout

        assert json.loads(run("auth", "status", "legacy", "--json", status=1))["status"] == "not_ready"
        run("login", "isolated", "--api-key-stdin", data="new-value\n")
        agent = home / ".niya" / "agent"
        assert (agent / "auth.json").is_file()
        for suffix in ("default", "env", "cli"):
            root = agent / "sessions"
            args = []
            if suffix != "default":
                env["NIYA_SESSION_DIR"] = str(home / "env")
                root = home / suffix
            if suffix == "cli":
                args = ["--session-dir", str(root)]
            run("rpc", "--no-mcp", "--session-id", f"probe-{suffix}", *args,
                data='{"type":"get_state"}\n')
            assert list(root.rglob(f"*probe-{suffix}.jsonl")), root
        assert (legacy / "auth.json").read_text(encoding="utf-8") == original
        assert not (legacy / "sessions").exists()
    print("Independent agent and session directories OK")


if __name__ == "__main__":
    main()
