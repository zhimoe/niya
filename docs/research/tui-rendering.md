# TUI 渲染实现调研

实现与验收以 [Niya 渲染约定](../conventions/tui-rendering.md)为准。以下为 Niya 排查滚动与闪烁问题时对 Rust、Go 和 TypeScript 终端库的实现对照。实测复现及帧数见 [TUI 渲染踩坑记录](../lessons/tui-rendering.md)。

| 实现 | 如何控制绘制 | 对 Niya 的启发 |
| --- | --- | --- |
| Rust · Ratatui 与 Crossterm | 组件写入当前单元格缓冲，`Terminal::draw` 根据上一缓冲计算差异，再由后端输出。格子的文本与样式分开表示。Crossterm 提供成对的同步更新命令。 | 先从状态合成可独立比较的行，再交由终端写入。维持一个已提交的帧缓存。同步更新包装整帧。 [Ratatui 渲染实现](https://www.ratatui.rs/concepts/rendering/under-the-hood/) · [Crossterm 同步更新](https://docs.rs/crossterm/latest/crossterm/terminal/struct.BeginSynchronizedUpdate.html) |
| Go · Bubble Tea 2.2.0 与 Ultraviolet | 事件循环更新模型，渲染器保存最新视图。定时器按配置帧率提交，空闲时暂停。同步更新根据终端模式响应启用。该版本在 Windows 关闭 Ultraviolet 的滚动优化。 | 应用状态逐条更新，屏幕提交合并到统一时钟。能力或几何变化时保留坐标差量路径。 [Bubble Tea 事件循环与定时器](https://github.com/charmbracelet/bubbletea/blob/v2.2.0/tea.go) · [Bubble Tea 终端渲染器](https://github.com/charmbracelet/bubbletea/blob/v2.2.0/cursed_renderer.go) |
| Go · tcell v2 | `SetContent` 修改逻辑单元格。`Show` 显示缓冲变化。`Sync` 用于重新同步物理画面。 | 区分普通滚动和缓存失效。显式刷新让渲染器重绘完整帧，避免先清屏再等待下一帧。 [tcell Screen 接口](https://pkg.go.dev/github.com/gdamore/tcell/v2#Screen) |
| TypeScript · Pi 1.6.0 | `requestRender` 合并绘制请求，普通帧有 16 ms 最小间隔。滚动可单独请求视口更新。输出行展开制表符并关闭每行的 SGR 和 OSC 8。 | 将滚轮、流式回复与状态栏接到同一帧边界。最终行的列宽、内容与样式作用域都需要独立成立。 [Pi 调度与行复位](https://github.com/earendil-works/pi/blob/v1.6.0/packages/tui/src/tui.ts) · [Pi 宽度处理](https://github.com/earendil-works/pi/blob/v1.6.0/packages/tui/src/utils.ts) |
| TypeScript · Ink 7.1.1 | 默认以 30 FPS 为渲染上限，可配置增量绘制。交互模式可以接管控制台输出，让日志与视图有序交替。 | 只限制每秒输入报告数会漏掉日志和流式内容。全屏输出由同一渲染路径接管。 [Ink 调度与控制台处理](https://github.com/vadimdemedes/ink/blob/v7.1.1/src/ink.tsx) |

这些库的差异主要在应用如何调度、以单元格还是行表达变化，以及如何适配后端。同步输出负责尽量把一次提交呈现为完整画面。即使终端支持该模式，频繁提交完整帧也会给终端和复用器增加处理压力。xterm.js 的流控文档说明，写入可以先进入解析队列，因此应用侧的一次写入和终端实际显示是两个观察点。 [Contour 同步输出规范](https://contour-terminal.org/vt-extensions/synchronized-output/) · [xterm.js 流控](https://xtermjs.org/docs/guides/flowcontrol/)
