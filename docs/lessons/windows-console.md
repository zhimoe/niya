# Windows 控制台兼容性

[原生控制台回归](../../tests/check_windows_console.py)覆盖自动化输入路径。传统控制台把粘贴的换行编码成普通 Enter。Niya 先比对剪贴板的 UTF-16 文本，展开按键重复次数，匹配时跳过鼠标和焦点记录。前缀匹配后最多等待 80 ms 收齐后续记录，只消费完整匹配的部分，保留末尾独立按下的 Enter。若首包过短、剪贴板不可读或超时，仍可能按普通键处理。实机复验见[验证缺口](../missing-features.md#验证缺口)。

## CMD 中文输入与回退

传统 CMD 可能没有 `TERM`。Niya 根据 `GetConsoleMode` 和启用虚拟终端输出的结果选择全屏。管道、文件和 `NUL` 走非交互入口。全屏帧提交后会把原生控制台光标移到实际的输入单元格，供 IME 放置候选窗口。退出时先刷新输出，再恢复原有代码页和输出模式。 [终端输入实现](../../src/niya/terminal_io.nim) · [TUI 渲染约定](../conventions/tui-rendering.md)

使用中文输入法时，先选字并确认编辑器显示汉字，再按 Enter 提交。宿主中的全屏输入仍异常时，可从运行包目录显式进入 Windows 原生行编辑，看到 `niya>` 即可输入。

```cmd
cmd /d /c "set TERM=dumb&& niya.exe"
```

## `/login` 隐藏输入不要被行输入模式重新打开回显

Windows 下 `readSecretTerminalLine` 曾先调用 `SetConsoleMode` 关闭 `ENABLE_ECHO_INPUT`，再直接调用 `readTerminalLine`。但 `readTerminalLine` 为了恢复行编辑模式，无条件将 `ENABLE_ECHO_INPUT` 重新置位，导致 `/login` 输入 API key 时在控制台明文回显。修复为 `readTerminalLine(line, echoInput = true)`，由 `readSecretTerminalLine` 显式传入 `echoInput = false` 保持无回显。 [终端输入实现](../../src/niya/terminal_io.nim)

## 用发布包复测

使用当前系统架构的单文件可执行程序（OpenSSL 3 与 CA 证书已内嵌）。以下命令以 x64 为例，ARM64 使用对应文件。 [Windows 构建与打包](../../README.md#binary-packages)

```powershell
python tests/check_windows_console.py dist/windows/niya-windows-x64.exe
python tests/check_acp.py dist/windows/niya-windows-x64.exe
python tests/check_http.py dist/windows/niya-windows-x64.exe
```

控制台脚本新开测试窗口，检查无 `TERM` 时启动、Unicode 和 emoji、原生行输入、拖选高亮、`NUL` 和退出后的控制台状态。自动化注入已转换的 Unicode 字符，实际候选窗口、选字与系统剪贴板要在传统 CMD 和 Windows Terminal 中手动核对。ACP 和 HTTP 脚本使用本地模拟模型，覆盖 stdio、loopback、SSE 和权限对话框。

Windows 目前没有受限子进程后端。用合法的 `--sandbox read-only` 和 `--sandbox workspace-write` 分别验证报错和退出行为。 [沙箱实现](../../src/niya/sandbox.nim) · [缺失功能与验证缺口](../missing-features.md)
