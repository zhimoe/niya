import std/os
from ./src/niya/release_info import NiyaVersion

version       = NiyaVersion
author        = "niya contributors"
description   = "Interactive and headless coding agent in Nim"
license       = "MIT"
srcDir        = "src"
bin           = @["niya"]

requires "nim >= 2.4.0"

task test, "Run the full niya unit and integration test suite":
  exec "nim c -d:release -o:" & addFileExt("niya", ExeExt) & " src/niya.nim"
  exec "nim c -r tests/test_all.nim"
