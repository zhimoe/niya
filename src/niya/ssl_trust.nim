## TLS trust store setup for Niya.
##
## Windows builds are single-file executables: OpenSSL is linked statically and
## the CA bundle is embedded at compile time, then materialized into the user's
## agent directory (or temp directory fallback) so OpenSSL can load it.

when defined(ssl):
  import std/net

  when defined(windows):
    import std/os
    import ./config

    const embeddedCacertPem = staticRead("cacert.pem")

    proc materializeCacert(dir: string): string =
      let target = dir / "cacert.pem"
      try:
        if fileExists(target) and readFile(target) == embeddedCacertPem:
          return target
        createDir(dir)
        writeFileAtomic(target, embeddedCacertPem)
        target
      except CatchableError:
        ""

    proc ensureEmbeddedCacert*(): string =
      ## Return a filesystem path containing the embedded CA bundle.
      let agentPath = materializeCacert(getAgentDir())
      if agentPath.len > 0:
        return agentPath
      result = materializeCacert(getTempDir() / "niya")
      if result.len == 0:
        raise newException(IOError, "Unable to materialize embedded CA certificates")

    proc newNiyaSslContext*(): SslContext =
      ## Create a verifying TLS context backed by the embedded CA bundle.
      newContext(verifyMode = CVerifyPeer, caFile = ensureEmbeddedCacert())
  else:
    proc newNiyaSslContext*(): SslContext =
      ## Create a verifying TLS context backed by the system CA bundle.
      newContext(verifyMode = CVerifyPeer)
