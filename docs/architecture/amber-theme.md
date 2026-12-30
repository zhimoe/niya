# Amber 终端配色

Niya 默认使用 **Amber Dark**。在浅色终端中，用 `NIYA_THEME=light niya` 启动 **Amber Light**。PowerShell 中先执行 `$env:NIYA_THEME = "light"`，再启动 `niya`。主题在启动时读取。色值和终端降级逻辑见 [amber_theme.nim](../../src/niya/amber_theme.nim)。

| Token | Amber Dark | Amber Light | 界面用途 |
| --- | --- | --- | --- |
| `accent` | `#E5BB66` | `#825600` | 品牌标志、主操作和思考动画 |
| `text` | `#D9DEE7` | `#252B35` | 正文、草稿和选中文字 |
| `muted` | `#A0A8B5` | `#505C6B` | 思考正文、工具参数和状态说明 |
| `dim` | `#8993A2` | `#5D6878` | 占位提示、快捷键和次级分隔符 |
| `background` | `#17191E` | `#F8F9FB` | 全屏历史区与状态栏底色 |
| `surface` | `#20242B` | `#EDEFF3` | 输入框、历史用户消息和悬浮用户消息的底色 |
| `selectedBg` | `#29303A` | `#DEE5EE` | 菜单当前选项和拖选文字的底色 |
| `border` | `#414954` | `#A5AFBC` | 表格边框和界面分隔线 |
| `success` | `#8BCB9B` | `#226B42` | 成功标记 ✓ 和新增行文字 |
| `error` | `#F08B92` | `#A72D40` | 失败标记 ✗、错误提示和删除行文字 |
| `warning` | `#EBA477` | `#984716` | 重试、缺少凭据和用量预警 |
| `info` | `#8DB8F2` | `#245CA6` | 工具名称和工具提示 |
| `link` | `#7CCAC9` | `#176B70` | 工具中的文件路径和 Markdown 链接 |
| `special` | `#B9A6E8` | `#7046A6` | 历史搜索等特殊模式 |
| `diffAddBg` | `#203429` | `#E0F0E5` | 差异中新增行的底色 |
| `diffRemoveBg` | `#3A252A` | `#F9E4E7` | 差异中删除行的底色 |

## 消息与工具

用户消息的底色使用 `surface`，单行正文只占一行。输入框同样使用 `surface`，空间足够时上下各留一行。等待模型时，状态行以 `accent` 显示循环动画。模型返回的思考文字直接使用 `muted`。

例如，`✓ Edit · src/auth.nim +2 −1` 中的工具名使用 `info`，路径使用 `link`。成功标记和新增计数使用 `success`，删除计数使用 `error`。展开差异时，新增和删除的底色分别使用 `diffAddBg` 和 `diffRemoveBg`。

## 终端适配

真彩色终端使用表中的 RGB 值。256 色终端采用接近的色阶，16 色终端使用对应的基础色。设置 `NO_COLOR=1` 可关闭配色，`✓`、`✗` 和差异行的 `+`、`-` 仍可区分状态。
