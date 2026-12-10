# 发布验收

同一版本线的正式补丁版本使用偶数补丁号，每次递增 2，例如 `0.8.0`、`0.8.2`、`0.8.4`。打包前同步 `src/niya/release_info.nim` 和发布标签中的版本号。

## 打包

从仓库根目录运行。默认只构建 x64 发布包；ARM64 包单独构建，通常只用于 UTM 虚拟机验证。准备 Nim 2.4.2 和 Python 3.11 或更新版本。Linux 与 Windows 目标还需要 Zig。macOS 目标在有 Xcode 命令行工具的 Mac 上构建，并使用 x86_64 的 OpenSSL 3 静态库和对应许可证。

```sh
python3 scripts/package_unix.py linux
python3 scripts/package_windows.py
```

macOS 使用同一脚本，并传入 x86_64 的 OpenSSL 静态库：

```sh
python3 scripts/package_unix.py macos \
  --openssl-lib-dir /path/to/x64/openssl \
  --openssl-license /path/to/x64/openssl/LICENSE.txt
```

从同一份 OpenSSL 3 源码配置 `darwin64-x86_64-cc`，使用 `MACOSX_DEPLOYMENT_TARGET=11.0`、`no-shared no-module no-tests`，再运行 `make build_libs`。

### ARM64（仅 UTM 验证）

日常打包不需要 ARM64。仅在需要进入 UTM 虚拟机验证时构建 Linux 或 Windows 版本：

```sh
python3 scripts/package_arm64.py linux
python3 scripts/package_arm64.py windows
```

macOS ARM64 需要 arm64 的 OpenSSL 静态库，配置方式为 `darwin64-arm64-cc`：

```sh
python3 scripts/package_arm64.py macos \
  --openssl-lib-dir /path/to/arm64/openssl \
  --openssl-license /path/to/arm64/openssl/LICENSE.txt
```

打包脚本在 `dist/<平台>` 下输出归档和可直接运行的架构目录。归档成员、二进制格式和架构核对后，从 `dist` 生成校验表。

```sh
cd dist
shasum -a 256 macos/*.tar.gz linux/*.tar.gz windows/*.zip > SHA256SUMS
shasum -a 256 -c SHA256SUMS
```

从归档解出二进制验证 `--version`、`--help` 和至少一条会连接模拟模型的运行路径。macOS 核对 Mach-O 最低系统版本和动态依赖，Linux 核对 ELF 架构与 glibc 版本，Windows 核对 PE 机器类型以及同架构的两份 DLL 和 CA 证书。记录实际使用的系统、是否使用兼容层及尚需确认的宿主环境。

## 两条曾漏测的交互路径

旧验收把模型的 `bash` 工具、RPC Bash 和 TUI 的 `!` 当成同一项。普通 `echo` 即使通过，用户键入的 Shell 别名仍可能因为没有加载交互配置而失效。PTY 回归会写入一份含 `ll` 别名的配置，键入 `!ll` 并检查结果，同时验证 `!!` 的上下文边界和忙时排队。 [PTY 回归](../../tests/check_tui_scroll.py) · [Shell 执行入口](../../src/niya/tools.nim)

`/copy` 与鼠标拖选走不同入口。全屏开启鼠标上报后，终端把拖动交给 Niya。旧版只处理滚轮，因此 `/copy` 正常时仍无法拖选。PTY 回归分别核对历史正文和未提交的中文草稿，Windows 原生测试检查高亮和终端恢复。 [PTY 回归](../../tests/check_tui_scroll.py) · [Windows 控制台测试](../../tests/check_windows_console.py) · [Herdr 鼠标路由](https://github.com/herdrdev/herdr/blob/v0.9.5/src/client/shell/mouse.rs)

## 发布验收

1. 用待发布的代码运行 `nimble test`，编译嵌入示例并执行 CI 中适用于当前平台的独立脚本。记录提交、Nim 版本、操作系统和 CPU 架构。 [CI 配置](../../.github/workflows/ci.yml)
2. 在 macOS 和 Linux 终端分别走模型 `bash`、RPC Bash、`!别名` 和 `!!`。核对流式输出、退出码、取消、排队和会话上下文。分别测试 `/copy`、历史拖选和草稿拖选，核对实际剪贴板文本。
3. 在支持的终端和复用器里验证全屏与普通模式、中文编辑、滚动触顶触底、流式期间滚动、窗口缩放和退出恢复。在 Herdr 中检查状态栏识别与鼠标转发。遇到闪烁时保存中间画面和原始 PTY 输出。 [TUI 踩坑记录](tui-rendering.md) · [Niya TUI 约定](../../AGENTS.md)
4. 用实际待发布的 Windows x64 和 ARM64 运行包分别测试原生控制台、ACP、HTTP 和打包依赖。记录 CMD 与 Windows Terminal 的 IME 候选窗口、系统剪贴板、管道和退出恢复。 [Windows 兼容性复测](windows-console.md)
5. 改到会话、权限或适配器时，用实际客户端复测对应入口。会话覆盖恢复、分支和回退预览。ACP 覆盖编辑器取消和权限卡。HTTP 覆盖事件重连和对话框响应。 [ACP 编辑器实测](acp-acceptance.md)

读源码 CI 时，按提交和 job 记录第一个失败步骤，区分已执行和跳过的后续测试。0.8.0 的本地与远端结果见 [main 状态与能力缺口](../../TODO.md)。
