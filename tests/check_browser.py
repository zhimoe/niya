"""End-to-end checks for the browser CLI, environment, reset, doctor, and RPC controls.

Usage:
    python3 tests/check_browser.py ./niya
"""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def norm(path):
    return os.path.normpath(str(path))


def run_cli(binary, args, cwd, env, expect=0, timeout=30):
    completed = subprocess.run(
        [str(binary), *args],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=timeout,
    )
    if completed.returncode != expect:
        raise AssertionError(
            "command failed: %s (expected %d, got %d)\nstdout:\n%s\nstderr:\n%s"
            % (" ".join(args), expect, completed.returncode,
               completed.stdout, completed.stderr))
    return completed


def run_json(binary, args, cwd, env, expect=0):
    completed = run_cli(binary, args + ["--json"], cwd, env, expect=expect)
    try:
        return json.loads(completed.stdout)
    except json.JSONDecodeError as error:
        raise AssertionError(
            "invalid JSON output for %s: %s\nstdout:\n%s\nstderr:\n%s"
            % (" ".join(args), error, completed.stdout, completed.stderr))


def write_fake_executable(path, posix_body, windows_body):
    path.parent.mkdir(parents=True, exist_ok=True)
    if os.name == "nt":
        path.write_text(windows_body, encoding="utf-8")
    else:
        path.write_text(posix_body, encoding="utf-8")
        path.chmod(0o755)


def main():
    if len(sys.argv) < 2:
        print("usage: check_browser.py <niya-binary>", file=sys.stderr)
        return 2
    binary = Path(sys.argv[1]).resolve()
    if not binary.exists():
        print("SKIP: niya binary not found: " + str(binary))
        return 0
    with tempfile.TemporaryDirectory(prefix="niya-browser-") as tmp:
        root = Path(tmp)
        workspace = root / "workspace"
        workspace.mkdir()
        agent = root / "agent"
        agent.mkdir()

        exe_suffix = ".exe" if os.name == "nt" else ""
        fake_chrome = root / ("chrome" + exe_suffix)
        write_fake_executable(
            fake_chrome,
            "#!/bin/sh\nexit 0\n",
            "@echo off\r\nexit /b 0\r\n",
        )
        bin_dir = agent / "bin"
        fake_agent_browser = bin_dir / ("agent-browser" + exe_suffix)
        write_fake_executable(
            fake_agent_browser,
            "#!/bin/sh\necho '[]'\n",
            "@echo off\r\necho []\r\n",
        )
        skill_dir = agent / "agent-browser" / "skill-data"
        skill_dir.mkdir(parents=True)

        env = dict(os.environ)
        for key in list(env):
            if key.upper().startswith("AGENT_BROWSER_") or key.upper() == "CHROME_PATH":
                env.pop(key, None)
        env.pop("NIYA_AGENT_DIR", None)
        env.pop("PI_CODING_AGENT_DIR", None)
        env["NO_COLOR"] = "1"

        base = ["browser", "--agent-dir", str(agent)]

        # Default status and auto-detected local agent-browser binary.
        status = run_json(binary, ["browser", "status", "--agent-dir", str(agent)],
                          workspace, env)
        assert status["mode"] == "auto-connect", status
        assert status["headed"] is False, status
        assert status["cdp"] == "9222", status
        assert norm(status["profileDir"]) == norm(agent / "browser-profile"), status
        assert norm(status["agentBrowser"]) == norm(fake_agent_browser), status

        # Configure an explicit Chrome path and inspect text output.
        run_json(binary, ["browser", "executable-path", str(fake_chrome),
                          "--agent-dir", str(agent)], workspace, env)
        status = run_json(binary, ["browser", "status", "--agent-dir", str(agent)],
                          workspace, env)
        assert norm(status["chrome"]) == norm(fake_chrome), status
        text = run_cli(binary, ["browser", "status", "--agent-dir", str(agent)],
                       workspace, env).stdout
        assert "Mode" in text and "Agent Browser" in text, text

        # Mode, headed, cdp, and profile-dir persistence.
        run_json(binary, ["browser", "mode", "profile", "--agent-dir", str(agent)],
                 workspace, env)
        status = run_json(binary, ["browser", "status", "--agent-dir", str(agent)],
                          workspace, env)
        assert status["mode"] == "profile" and not status["headed"], status
        run_json(binary, ["browser", "headed", "on", "--agent-dir", str(agent)],
                 workspace, env)
        status = run_json(binary, ["browser", "status", "--agent-dir", str(agent)],
                          workspace, env)
        assert status["headed"] is True, status
        run_json(binary, ["browser", "mode", "cdp", "--cdp", "9333",
                          "--agent-dir", str(agent)], workspace, env)
        status = run_json(binary, ["browser", "status", "--agent-dir", str(agent)],
                          workspace, env)
        assert status["mode"] == "cdp" and status["cdp"] == "9333", status
        run_json(binary, ["browser", "cdp", "9444", "--agent-dir", str(agent)],
                 workspace, env)
        status = run_json(binary, ["browser", "status", "--agent-dir", str(agent)],
                          workspace, env)
        assert status["mode"] == "cdp" and status["cdp"] == "9444", status

        # Auto-connect environment includes executable, skills dir, PATH, and pinning.
        run_json(binary, ["browser", "mode", "auto-connect", "--agent-dir", str(agent)],
                 workspace, env)
        env_auto = run_json(binary, ["browser", "env", "--agent-dir", str(agent)],
                            workspace, env)["env"]
        assert env_auto["AGENT_BROWSER_AUTO_CONNECT"] == "1", env_auto
        assert env_auto["AGENT_BROWSER_PIN_TAB"] == "1", env_auto
        assert norm(env_auto["AGENT_BROWSER_EXECUTABLE_PATH"]) == norm(fake_chrome), env_auto
        assert norm(env_auto["AGENT_BROWSER_SKILLS_DIR"]) == norm(skill_dir), env_auto
        assert norm(env_auto["PATH"]).split(os.pathsep)[0] == norm(bin_dir), env_auto

        # CDP environment selects the configured target.
        env_cdp = run_json(binary, ["browser", "env", "--agent-dir", str(agent)],
                           workspace, env)["env"]
        run_json(binary, ["browser", "mode", "cdp", "--cdp", "9555",
                          "--agent-dir", str(agent)], workspace, env)
        env_cdp = run_json(binary, ["browser", "env", "--agent-dir", str(agent)],
                           workspace, env)["env"]
        assert env_cdp["AGENT_BROWSER_CDP"] == "9555", env_cdp
        assert env_cdp["AGENT_BROWSER_PIN_TAB"] == "1", env_cdp
        assert "AGENT_BROWSER_AUTO_CONNECT" not in env_cdp, env_cdp

        # Isolated headed mode leaks no persistent target.
        run_json(binary, ["browser", "mode", "isolated", "--agent-dir", str(agent)],
                 workspace, env)
        env_iso = run_json(binary, ["browser", "env", "--agent-dir", str(agent)],
                           workspace, env)["env"]
        assert env_iso["AGENT_BROWSER_HEADED"] == "1", env_iso
        for key in ["AGENT_BROWSER_PROFILE", "AGENT_BROWSER_AUTO_CONNECT",
                    "AGENT_BROWSER_CDP", "AGENT_BROWSER_PIN_TAB"]:
            assert key not in env_iso, (key, env_iso)

        # Dedicated profile directory and URL validation.
        custom_profile = root / "custom-profile"
        run_json(binary, ["browser", "profile-dir", str(custom_profile),
                          "--agent-dir", str(agent)], workspace, env)
        status = run_json(binary, ["browser", "status", "--agent-dir", str(agent)],
                          workspace, env)
        assert norm(status["profileDir"]) == norm(custom_profile), status
        bad_login = run_cli(binary, ["browser", "login", "file:///etc/passwd",
                                     "--agent-dir", str(agent)],
                            workspace, env, expect=1)
        assert "http(s)" in bad_login.stderr, bad_login.stderr

        # Reset clears the configured profile when the login window is closed.
        status = run_json(binary, ["browser", "status", "--agent-dir", str(agent)],
                          workspace, env)
        expected_mode = "isolated"
        if not status["loginWindowOpen"]:
            run_json(binary, ["browser", "mode", "profile", "--agent-dir", str(agent)],
                     workspace, env)
            expected_mode = "profile"
            custom_profile.mkdir(parents=True, exist_ok=True)
            marker = custom_profile / "marker.txt"
            marker.write_text("login data", encoding="utf-8")
            run_json(binary, ["browser", "reset", "--agent-dir", str(agent)],
                     workspace, env)
            assert custom_profile.is_dir() and not marker.exists()
        else:
            print("  (skipping reset mutation because port 19222 is in use)")

        # Invalid mode is rejected and settings.json is valid JSON.
        bad_mode = run_cli(binary, ["browser", "mode", "bogus",
                                    "--agent-dir", str(agent)],
                           workspace, env, expect=1)
        assert "Invalid browser mode" in bad_mode.stderr, bad_mode.stderr
        settings = json.loads((agent / "settings.json").read_text(encoding="utf-8"))
        assert settings["browser"]["mode"] == expected_mode, settings

        # Doctor reports browser readiness without failing.
        doctor = run_json(binary, ["doctor", "--agent-dir", str(agent)],
                          workspace, env)
        browser_checks = [c for c in doctor["checks"] if c["name"] == "browser"]
        assert len(browser_checks) == 1, doctor["checks"]
        assert browser_checks[0]["status"] == "ok", browser_checks[0]

        # RPC browser status/config commands round-trip and persist.
        (agent / "models.json").write_text(json.dumps({"providers": {
            "local-test": {
                "api": "openai-completions",
                "apiKey": "test",
                "baseUrl": "http://127.0.0.1:9/v1",
                "models": [{"id": "cli"}],
            }
        }}), encoding="utf-8")
        rpc_commands = "\n".join([
            json.dumps({"id": "b1", "type": "get_browser_status"}),
            json.dumps({"id": "b2", "type": "set_browser_config",
                        "mode": "isolated", "headed": True, "cdp": "9666"}),
            json.dumps({"id": "b3", "type": "get_browser_status"}),
            json.dumps({"id": "b5", "type": "set_browser_config",
                        "mode": "cdp", "cdp": "9777"}),
            json.dumps({"id": "b6", "type": "bash",
                        "command": "printf '%s|%s' \"$AGENT_BROWSER_CDP\" \"$AGENT_BROWSER_PIN_TAB\""}),
        ]) + "\n"
        rpc = subprocess.run(
            [str(binary), "--mode", "rpc", "--no-mcp", "--agent-dir", str(agent),
             "--model", "local-test/cli"],
            cwd=str(workspace),
            env=env,
            input=rpc_commands,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=30,
        )
        if rpc.returncode != 0:
            raise AssertionError("RPC exited %d:\n%s\n%s" % (
                rpc.returncode, rpc.stdout, rpc.stderr))
        rpc_by_id = {}
        for line in rpc.stdout.splitlines():
            line = line.strip()
            if not line:
                continue
            record = json.loads(line)
            if record.get("type") == "response":
                rpc_by_id[record.get("id")] = record
        assert rpc_by_id["b1"]["success"], rpc_by_id["b1"]
        assert rpc_by_id["b1"]["data"]["mode"] == expected_mode, rpc_by_id["b1"]
        assert rpc_by_id["b2"]["success"], rpc_by_id["b2"]
        assert rpc_by_id["b2"]["data"]["mode"] == "isolated", rpc_by_id["b2"]
        assert rpc_by_id["b2"]["data"]["headed"] is True, rpc_by_id["b2"]
        assert rpc_by_id["b3"]["data"]["cdp"] == "9666", rpc_by_id["b3"]
        assert rpc_by_id["b5"]["success"], rpc_by_id["b5"]
        assert rpc_by_id["b6"]["success"], rpc_by_id["b6"]
        assert "9777|1" in rpc_by_id["b6"]["data"]["output"], rpc_by_id["b6"]

        # Invalid RPC browser mode fails cleanly.
        bad_rpc = subprocess.run(
            [str(binary), "--mode", "rpc", "--no-mcp", "--agent-dir", str(agent),
             "--model", "local-test/cli"],
            cwd=str(workspace),
            env=env,
            input=json.dumps({"id": "b4", "type": "set_browser_config", "mode": "nope"}) + "\n",
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=30,
        )
        responses = [json.loads(line) for line in bad_rpc.stdout.splitlines() if line.strip()]
        b4 = next(r for r in responses if r.get("id") == "b4")
        assert b4["success"] is False and "Invalid browser mode" in b4["error"], b4

    print("Browser CLI, env, reset, doctor, and RPC checks OK")


if __name__ == "__main__":
    main()
