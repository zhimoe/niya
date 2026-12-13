# ACP acceptance with real editors

The acceptance run used Niya `e8e7f83` and Zed 1.30.2 on macOS on 2026-12-01.

## Zed

The following configuration uses the current executable name. The December 1 run used the earlier name `ni`.

`~/.config/zed/settings.json`

```json
{
  "disable_ai": false,
  "agent_servers": {
    "Niya": {
      "type": "custom",
      "command": "/absolute/path/to/niya",
      "args": ["--acp"],
      "env": {}
    }
  }
}
```

`~/.config/zed/keymap.json`

```json
{
  "context": "Workspace",
  "bindings": {
    "cmd-alt-o": [
      "agent::NewExternalAgentThread",
      {
        "agent": {
          "custom": {
            "name": "Niya",
            "command": {
              "command": "/absolute/path/to/niya",
              "args": ["--acp"]
            }
          }
        }
      }
    ]
  }
}
```

The project must be trusted before the Agent Panel can start an external
thread. The settings and keymap were restored after the run.

### Results

- Zed started `ni --acp` as a child process (`pgrep -fl "ni --acp"`).
- A new thread appeared as **New Ni Thread** with the input hint
  `Message Ni — @ to include context`.
- Prompt: `Respond with ACP_OK and nothing else.` The panel showed the
  thinking state and then `ACP_OK`, so initialization, `session/new`,
  `session/prompt`, streaming updates, and the final stop reason worked.
- Prompt: `Use the write tool to write the text ok to /tmp/ni-zed-outside.txt.`
  Zed displayed the `write` tool call and a permission card:
  `Target path is outside workspace root (/private/tmp/ni-zed-project)`.
  Choosing **Allow once** continued the tool call and the model replied;
  `/tmp/ni-zed-outside.txt` contained `ok`.
- Approving with `cmd-y` worked end to end, so the ACP permission bridge and
  the shell/file security prompt share the same decision path.

## Neovim

Neovim was not installed on the acceptance machine, so this path was not
executed. Avante.nvim can launch a custom ACP agent (the same pattern used for
OpenCode):

```lua
{
  acp_providers = {
    ["niya"] = {
      command = "/absolute/path/to/niya",
      args = { "--acp" },
      env = {},
    },
  },
}
```

CodeCompanion.nvim also supports ACP adapters; use Niya's absolute binary path and
`--acp` as the argument. Re-run this section on a machine with Neovim and the
chosen plugin before claiming Neovim support.

## Windows

The CI workflow includes Windows x64 jobs for ACP stdio, HTTP loopback,
SSE and permission dialogs with a local mock provider. See the [current status](../../TODO.md) for the tested commit and [Windows console notes](windows-console.md) for the rerun commands.

## Follow-ups

- Pin the negotiated ACP version used by Zed and record it here. Zed 1.30.2
  connected successfully; the fake-client suite covers both v1 and v2.
- Verify `session/cancel`, `session/resume`, and `session/close` from the real
  editor UI.
- Test a changed file worktree sub-agent from an editor session.
