import std/os
when defined(windows):
  import std/strutils

proc storagePath*(path: string): string =
  ## Keep the stored path portable and use the Windows extended spelling for I/O.
  when defined(windows):
    if path.len == 0 or path.startsWith(r"\\?\") or path.startsWith(r"\\.\"):
      return path
    let absolute = normalizedPath(absolutePath(path)).replace('/', '\\')
    if absolute.startsWith(r"\\"):
      return r"\\?\UNC\" & absolute[2 .. ^1]
    return r"\\?\" & absolute
  else:
    path

proc createStorageDir*(path: string) =
  when defined(windows):
    let native = storagePath(path)
    if path.len == 0 or dirExists(native):
      return
    let parent = parentDir(path)
    if parent.len > 0 and parent != path:
      createStorageDir(parent)
    discard existsOrCreateDir(native)
  else:
    createDir(path)

proc expandStoragePath*(path: string): string =
  result = expandFilename(storagePath(path))
  when defined(windows):
    if result.startsWith(r"\\?\UNC\"):
      result = r"\\" & result[8 .. ^1]
    elif result.startsWith(r"\\?\"):
      result = result[4 .. ^1]
