# 三平台构建验收

2026-12-02，本地构建使用源码提交 [`584e88e`](https://github.com/zhimoe/niya/commit/584e88e68797fa505cf594c85fe2006405928c89)。当时的二进制报告 `ni 0.6.0`，已发布的 `v0.6.0` 标签指向较早的 `1d2fdc5`。下列校验值对应本次构建生成的归档。 [打包命令](release-checks.md#打包)

0.8.0 源码与 CI 的验证结果单列在[当前验收范围](../../TODO.md#验证范围)。

## 构建与验证

使用 Nim 2.4.2、Zig 0.17.1 和 Apple Clang 21。macOS 包的最低部署版本为 11.0，静态链接 OpenSSL 3.5.10。Linux 以 glibc 2.28 为构建目标，运行时使用系统的 OpenSSL 和 CA 证书。Windows 包包含匹配架构的 OpenSSL DLL、CA 证书和许可证。

| 平台 | 验证结果 |
| --- | --- |
| macOS | ARM64 本机的 `nimble test` 通过 98 个用例，SDK 示例检查和六组独立回归通过。发行包的启动、ACP 和 HTTP/SSE 在 ARM64 与 Rosetta 下的 x64 均通过。 |
| Linux | Ubuntu 24.04 ARM64 容器启用 bubblewrap 后，`nimble test` 通过 98 个用例。两种架构的发行包均通过 PTY、rewind、进阶子 Agent、ACP、HTTP/SSE 和 Goal/hooks 回归。 |
| Windows | 两种架构均校验了归档、PE 机器类型、OpenSSL DLL 与 CA 证书。x64 在 Wine 11.0 下通过启动、参数校验和模拟模型往返。ARM64 包运行、原生控制台的 IME 和剪贴板仍待实测。 |

## 推送后的源码 CI

提交 `f0ea2c2` 的 GitHub Actions 在 Linux x64 和 Windows x64 的 Nim 套件中报告失败。这里的工作流从源码构建测试二进制。 [本次 CI](https://github.com/zhimoe/niya/actions/runs/46821380413)

- Linux x64 的 bubblewrap 工作区可写测试返回非零，且工作区内没有生成预期文件。运行日志未记录该命令的 stderr。 [Linux 作业](https://github.com/zhimoe/niya/actions/runs/46821380413/job/143255676665)
- Windows x64 的 rewind 和 checkpoint 在较长的快照路径上出现文件系统错误，子 Agent 结果和 Shell hook 的 stderr 回执也有断言失败。ACP、HTTP 与原生控制台步骤未运行。 [Windows 作业](https://github.com/zhimoe/niya/actions/runs/46821380413/job/143255676221) · [Windows 控制台复测](windows-console.md)

## 归档校验

以下为更名前的原始归档名，路径相对于当时的 `dist/`，可用 `shasum -a 256 -c SHA256SUMS` 验证手头这一批归档。

```text
6dac8bcfbff55250b1f3210d577c8f9f991da0e3d985fcbd4d18c890f4e86811  macos/ni-macos-arm64.tar.gz
767a104fa4b3688709cc6ef916bd5d0d18f0c3e8b49441f447f509943223beb4  macos/ni-macos-x64.tar.gz
985a53fbfe8091f4e1c82a1aadffd2630c7f3829ff3a42114c09a393d567030b  linux/ni-linux-arm64.tar.gz
4d168016a23de9da2ae85796d3e012a684de56f2da30ab3e27fe033e48ee5be4  linux/ni-linux-x64.tar.gz
6d8115853c510cf3bc04e2795752452a9a9aac97ff764a2489bfa9a5e67286ab  windows/ni-windows-arm64.zip
3598f6ff37b400646c6ef3e6b642be666be4a41a6860b24f17d06a183f0ca8a0  windows/ni-windows-x64.zip
```
