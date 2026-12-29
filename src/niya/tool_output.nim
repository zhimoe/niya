import ./types

proc errorOutput*(msg: string): ToolOutput =
  ToolOutput(content: @[textBlock(msg)], isError: true)

proc okTextOutput*(msg: string, diff = "", fullPath = ""): ToolOutput =
  ToolOutput(content: @[textBlock(msg)], isError: false, diff: diff, fullOutputPath: fullPath)
