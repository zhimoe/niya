# NimScript compiler configuration for niya
switch("mm", "yrc")
switch("threads", "on")
switch("define", "ssl")
switch("path", "src")

when defined(windows) and not defined(sslVersion):
  when defined(amd64):
    switch("define", "sslVersion=3-x64")
  else:
    switch("define", "sslVersion=3")
# begin Nimble config (version 2)
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config
