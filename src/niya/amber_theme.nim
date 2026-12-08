# Amber color roles for the terminal interface.
import std/[os, strutils]

type AmberToken* {.pure.} = enum
  accent, text, muted, dim, background, surface, selectedBg, border,
  success, error, warning, info, link, special, diffAddBg, diffRemoveBg

const palette: array[AmberToken, tuple[dark, light, dark16, light16: int]] = [
  AmberToken.accent: (0xE5BB66, 0x825600, 11, 3),
  AmberToken.text: (0xD9DEE7, 0x252B35, 15, 0),
  AmberToken.muted: (0xA0A8B5, 0x505C6B, 7, 8),
  AmberToken.dim: (0x8993A2, 0x5D6878, 7, 8),
  AmberToken.background: (0x17191E, 0xF8F9FB, 0, 15),
  AmberToken.surface: (0x20242B, 0xEDEFF3, 8, 7),
  AmberToken.selectedBg: (0x29303A, 0xDEE5EE, 4, 8),
  AmberToken.border: (0x414954, 0xA5AFBC, 8, 7),
  AmberToken.success: (0x8BCB9B, 0x226B42, 10, 2),
  AmberToken.error: (0xF08B92, 0xA72D40, 9, 1),
  AmberToken.warning: (0xEBA477, 0x984716, 11, 3),
  AmberToken.info: (0x8DB8F2, 0x245CA6, 12, 4),
  AmberToken.link: (0x7CCAC9, 0x176B70, 14, 6),
  AmberToken.special: (0xB9A6E8, 0x7046A6, 13, 5),
  AmberToken.diffAddBg: (0x203429, 0xE0F0E5, 0, 15),
  AmberToken.diffRemoveBg: (0x3A252A, 0xF9E4E7, 0, 15),
]

type UiColorDepth = enum ansi16, ansi256, trueColor

proc terminalColorDepth(): UiColorDepth =
  let term = getEnv("TERM").toLowerAscii()
  let program = getEnv("TERM_PROGRAM").toLowerAscii()
  if getEnv("COLORTERM").toLowerAscii() in ["truecolor", "24bit"] or
      "direct" in term or getEnv("WT_SESSION").len > 0 or
      program in ["iterm.app", "wezterm", "vscode", "ghostty"] or term in ["xterm-kitty", "xterm-ghostty"]:
    trueColor
  elif "256color" in term: ansi256
  else: ansi16

proc nearest256(r, g, b: int): int =
  const levels = [0, 95, 135, 175, 215, 255]
  var best = high(int)
  for index in 16 .. 255:
    let n = index - 16
    let gray = 8 + (index - 232) * 10
    let dr = r - (if index < 232: levels[n div 36] else: gray)
    let dg = g - (if index < 232: levels[n div 6 mod 6] else: gray)
    let db = b - (if index < 232: levels[n mod 6] else: gray)
    let distance = dr * dr + dg * dg + db * db
    if distance < best:
      best = distance
      result = index

let colors = block:
  var codes: array[AmberToken, tuple[fg, bg: string]]
  let light = getEnv("NIYA_THEME").toLowerAscii() == "light"
  let depth = terminalColorDepth()
  for token, color in palette:
    let rgb = if light: color.light else: color.dark
    let r = rgb shr 16
    let g = rgb shr 8 and 255
    let b = rgb and 255
    case depth
    of ansi16:
      let index = if light: color.light16 else: color.dark16
      let fg = if index < 8: 30 + index else: 90 + index - 8
      codes[token] = ($fg, $(fg + 10))
    of ansi256:
      let value = $nearest256(r, g, b)
      codes[token] = ("38;5;" & value, "48;5;" & value)
    of trueColor:
      let value = $r & ";" & $g & ";" & $b
      codes[token] = ("38;2;" & value, "48;2;" & value)
  codes

proc fg*(token: AmberToken): string = colors[token].fg
proc bg*(token: AmberToken): string = colors[token].bg
