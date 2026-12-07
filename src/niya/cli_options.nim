import std/strutils
import ./[types, trust]

type CliArgumentError* = object of ValueError

proc optionValue*(args: openArray[string], index: var int): string =
  let flag = args[index]
  if index + 1 >= args.len:
    raise newException(CliArgumentError, "Missing value for " & flag)
  let value = args[index + 1]
  # Preserve values such as `--tools -bash` and free-form prompt text.
  let optionLike = value in ["-a", "-na", "-h", "-v", "-p", "-m", "-c", "-r", "-n", "-t", "-nt",
    "-ns", "-np", "-nc", "-l"] or (value.startsWith("--") and value.find(Whitespace) < 0)
  if value.len == 0 or optionLike:
    raise newException(CliArgumentError, "Missing value for " & flag)
  inc index
  value

proc securityOption*(value: string): SecurityMode =
  case value.toLowerAscii()
  of "strict": smStrict
  of "balanced": smBalanced
  of "permissive": smPermissive
  else: raise newException(CliArgumentError, "--security expects strict, balanced, or permissive")

proc sandboxOption*(value: string): SandboxMode =
  case value.toLowerAscii()
  of "off": sandboxOff
  of "read-only": sandboxReadOnly
  of "workspace-write": sandboxWorkspaceWrite
  else: raise newException(CliArgumentError, "--sandbox expects off, read-only, or workspace-write")

proc integerOption*(value, flag: string, minimum, maximum: int): int =
  let message = flag & " expects an integer between " & $minimum & " and " & $maximum
  try:
    result = parseInt(value)
  except ValueError:
    raise newException(CliArgumentError, message)
  if result < minimum or result > maximum:
    raise newException(CliArgumentError, message)
