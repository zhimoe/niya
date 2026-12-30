"""End-to-end checks for agent-browser environment injection, profile reset, doctor, and RPC controls.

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


def run_rpc(binary, agent, workspace, env, commands, timeout=30):
    payload = "\n".join(json.dumps(cmd) for cmd in commands) + "\n"
    proc = subprocess.run(
        [str(binary), "--mode", "rpc", "--no-mcp", "--agent-dir", str(agent),
         "--model", "local-test/cli"],
        cwd=str(workspace),
        env=env,
        input=payload,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=timeout,
    )
    if proc.returncode != 0:
        raise AssertionError("RPC exited %d:\n%s\n%s" % (
            proc.returncode, proc.stdout, proc.stderr))
    by_id = {}
    for line in proc.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        record = json.loads(line)
        if record.get("type") == "response":
            by_id[record.get("id")] = record
    return by_id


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
        print("niya binary not found: " + str(binary), file=sys.stderr)
        return 2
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
        (agent / "models.json").write_text(json.dumps({"providers": {
            "local-test": {
                "api": "openai-completions",
                "apiKey": "test",
                "baseUrl": "http://127.0.0.1:9/v1",
                "models": [{"id": "cli"}],
            }
        }}), encoding="utf-8")

        env = dict(os.environ)
        for key in list(env):
            if key.upper().startswith("AGENT_BROWSER_") or key.upper() == "CHROME_PATH":
                env.pop(key, None)
        env.pop("NIYA_AGENT_DIR", None)
        env.pop("PI_CODING_AGENT_DIR", None)
        env["NO_COLOR"] = "1"

        dump_env_cmd = (
            "printf '%s|%s|%s|%s|%s|%s|%s' "
            "\"$AGENT_BROWSER_AUTO_CONNECT\" \"$AGENT_BROWSER_CDP\" "
            "\"$AGENT_BROWSER_PIN_TAB\" \"$AGENT_BROWSER_HEADED\" "
            "\"$AGENT_BROWSER_EXECUTABLE_PATH\" \"$AGENT_BROWSER_SKILLS_DIR\" \"$PATH\""
        )

        if os.name == "nt":
            # Git Bash prepends its runtime paths and maps drives to MSYS paths.
            # Verify actual executable resolution, converting back to native form.
            dump_env_cmd = dump_env_cmd.replace('"$PATH"', '"$(cygpath -aw "$(command -v agent-browser.exe)")"')

        # Default status, auto-detected local agent-browser binary, and shell env injection.
        res = run_rpc(binary, agent, workspace, env, [
            {"id": "s0", "type": "get_browser_status"},
            {"id": "cfg_chrome", "type": "set_browser_config",
             "executablePath": str(fake_chrome)},
            {"id": "env_auto", "type": "bash", "command": dump_env_cmd},
            {"id": "cfg_cdp", "type": "set_browser_config",
             "mode": "cdp", "cdp": "9555"},
            {"id": "env_cdp", "type": "bash", "command": dump_env_cmd},
            {"id": "cfg_iso", "type": "set_browser_config",
             "mode": "isolated", "headed": True},
            {"id": "env_iso", "type": "bash", "command": dump_env_cmd},
        ])
        s0 = res["s0"]["data"]
        assert res["s0"]["success"], res["s0"]
        assert s0["mode"] == "auto-connect", s0
        assert s0["headed"] is False, s0
        assert s0["cdp"] == "9222", s0
        assert norm(s0["profileDir"]) == norm(agent / "browser-profile"), s0
        assert norm(s0["agentBrowser"]) == norm(fake_agent_browser), s0

        assert res["cfg_chrome"]["success"], res["cfg_chrome"]
        assert norm(res["cfg_chrome"]["data"]["chrome"]) == norm(fake_chrome), res["cfg_chrome"]

        auto_parts = res["env_auto"]["data"]["output"].split("|")
        assert auto_parts[0] == "1", auto_parts
        assert auto_parts[1] == "", auto_parts
        assert auto_parts[2] == "1", auto_parts
        assert norm(auto_parts[4]) == norm(fake_chrome), auto_parts
        assert norm(auto_parts[5]) == norm(skill_dir), auto_parts
        if os.name == "nt":
            assert os.path.samefile(auto_parts[6], fake_agent_browser), auto_parts
        else:
            assert norm(auto_parts[6].split(os.pathsep)[0]) == norm(bin_dir), auto_parts

        cdp_parts = res["env_cdp"]["data"]["output"].split("|")
        assert cdp_parts[0] == "", cdp_parts
        assert cdp_parts[1] == "9555", cdp_parts
        assert cdp_parts[2] == "1", cdp_parts

        iso_parts = res["env_iso"]["data"]["output"].split("|")
        assert iso_parts[0] == "" and iso_parts[1] == "" and iso_parts[2] == "", iso_parts
        assert iso_parts[3] == "1", iso_parts

        # Custom profile directory, URL validation, and safe reset when login window is closed.
        custom_profile = root / "custom-profile"
        res2 = run_rpc(binary, agent, workspace, env, [
            {"id": "cfg_prof", "type": "set_browser_config",
             "profileDir": str(custom_profile)},
            {"id": "bad_login", "type": "open_browser_login",
             "url": "file:///etc/passwd"},
            {"id": "bad_mode", "type": "set_browser_config", "mode": "nope"},
        ])
        assert res2["cfg_prof"]["success"], res2["cfg_prof"]
        assert norm(res2["cfg_prof"]["data"]["profileDir"]) == norm(custom_profile), res2["cfg_prof"]
        assert res2["bad_login"]["success"] is False and "http(s)" in res2["bad_login"]["error"], res2["bad_login"]
        assert res2["bad_mode"]["success"] is False and "Invalid browser mode" in res2["bad_mode"]["error"], res2["bad_mode"]

        expected_mode = "isolated"
        if not res2["cfg_prof"]["data"]["loginWindowOpen"]:
            custom_profile.mkdir(parents=True, exist_ok=True)
            marker = custom_profile / "marker.txt"
            marker.write_text("login data", encoding="utf-8")
            res3 = run_rpc(binary, agent, workspace, env, [
                {"id": "set_prof", "type": "set_browser_config", "mode": "profile"},
                {"id": "reset", "type": "reset_browser_profile"},
            ])
            assert res3["set_prof"]["success"] and res3["reset"]["success"], res3
            assert custom_profile.is_dir() and not marker.exists()
            expected_mode = "profile"
        else:
            print("  (skipping reset mutation because port 19222 is in use)")

        settings = json.loads((agent / "settings.json").read_text(encoding="utf-8"))
        assert settings["browser"]["mode"] == expected_mode, settings

        # Doctor reports browser readiness without failing.
        doctor = run_json(binary, ["doctor", "--agent-dir", str(agent)],
                          workspace, env)
        browser_checks = [c for c in doctor["checks"] if c["name"] == "browser"]
        assert len(browser_checks) == 1, doctor["checks"]
        assert browser_checks[0]["status"] == "ok", browser_checks[0]

    print("Browser env, reset, doctor, and RPC checks OK")


if __name__ == "__main__":
    raise SystemExit(main())
