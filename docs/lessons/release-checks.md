# 发布验收

同一版本线的正式补丁版本使用偶数补丁号，每次递增 2，例如 `0.8.0`、`0.8.2`、`0.8.4`。打包前同步 `src/niya/release_info.nim` 和发布标签中的版本号。

## 自动发布

推送形如 `v0.8.6` 的标签会触发 [Release 工作流](../../.github/workflows/release.yml)：

1. 校验标签与 `src/niya/release_info.nim` 的 `NiyaVersion` 一致，且标签提交可从 `origin/main` 到达。
2. 在 Linux 上执行 `nim check`、`nimble test` 和嵌入示例检查，然后构建 Linux 与 Windows x64 包。
3. 在 `macos-15-intel` 上用固定版本的 OpenSSL 3（当前为 3.5.10）静态库构建 macOS x64 包，并用 `lipo`、`otool` 检查架构、最低系统版本和动态依赖。
4. 解包冒烟测试、生成 `SHA256SUMS`，创建或更新 GitHub Release。

```sh
git tag -a v0.8.6 -m "Niya 0.8.6"
git push origin v0.8.6
```

已有标签可以在 Actions 的 Release 工作流里手动输入标签补发，例如 `v0.8.6`；工作流会校验标签指向的提交仍满足上述版本和分支条件。若旧标签带有后续才修复的 lint 问题，可同时勾选 `skip_lint` 跳过风格检查；新版本仍应通过标签推送触发的完整检查。自动工作流只覆盖编译、单元/集成测试和包结构检查，下面的打包与发布验收步骤仍用于发布前的人工交互验证。

### Homebrew tap（尚未启用）

Homebrew 不能直接安装 GitHub Release 资产，需要一个独立 tap 仓库（例如 `zhimoe/homebrew-tap`）存放 `Formula/niya.rb`。启用时需要：

1. 创建公开的 tap 仓库，formula 引用 `niya-macos-x64.tar.gz` 的版本化 URL 和 `sha256`；Apple Silicon 通过 Rosetta 2 运行 x64 包。
2. 在 `zhimoe/niya` 仓库配置可写 tap 的 PAT secret，并在 Release 工作流的发布阶段更新 formula。
3. 用户执行 `brew tap zhimoe/tap && brew install niya`。

在 tap 仓库和 token 就绪前，用户安装入口只有 `install.sh`、平台归档和源码构建，不要发布无法使用的 `brew install` 命令。

## 打包

日常发布由标签触发的 CI 完成，以下命令用于本地复现、排查或构建 ARM64 验证包。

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
3. 在支持的终端和复用器里验证全屏与普通模式、中文编辑、滚动触顶触底、流式期间滚动、窗口缩放和退出恢复。在 Herdr 中检查状态栏识别与鼠标转发。遇到闪烁时保存中间画面和原始 PTY 输出。 [TUI 踩坑记录](tui-rendering.md) · [Niya TUI 渲染约定](../conventions/tui-rendering.md)
4. 用实际待发布的 Windows x64 和 ARM64 运行包分别测试原生控制台、ACP、HTTP 和打包依赖。记录 CMD 与 Windows Terminal 的 IME 候选窗口、系统剪贴板、管道和退出恢复。 [Windows 兼容性复测](windows-console.md)
5. 改到会话、权限或适配器时，用实际客户端复测对应入口。会话覆盖恢复、分支和回退预览。ACP 覆盖编辑器取消和权限卡。HTTP 覆盖事件重连和对话框响应。
6. 发布后运行 `install.sh`（macOS/Linux），确认校验和、安装目录与 `niya --version` 都对应新标签；同时确认 `SHA256SUMS` 能通过 `shasum -a 256 -c` 或 `sha256sum -c`。

读源码 CI 时，按提交和 job 记录第一个失败步骤，区分已执行和跳过的后续测试。当前待补齐的平台复测与缺失能力见 [关键缺失功能与能力缺口](../missing-features.md)。
