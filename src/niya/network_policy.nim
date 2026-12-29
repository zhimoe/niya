import std/[net, nativesockets, strutils]

proc privateV4(a, b: byte): bool =
  a in [0'u8, 10, 127] or a >= 224 or (a == 100 and b.int in 64..127) or
    (a == 169 and b == 254) or (a == 172 and b.int in 16..31) or
    (a == 192 and b == 168) or (a == 198 and b.int in 18..19)

proc isPrivateHost*(host: string): bool =
  let h = host.strip(chars = {'[', ']', '.'}).toLowerAscii()
  if h.len == 0 or h == "localhost" or h.endsWith(".localhost") or
      h.endsWith(".local") or h.endsWith(".internal") or '%' in h: return true
  try:
    let ip = parseIpAddress(h)
    if ip.family == IpAddressFamily.IPv4:
      return $ip != h or privateV4(ip.address_v4[0], ip.address_v4[1])
    let v = ip.address_v6
    if v[0..9] == default(array[10, byte]) and v[10] == 255 and v[11] == 255:
      return privateV4(v[12], v[13])
    return (v[0] and 0xe0) != 0x20
  except ValueError:
    if ':' in h: return true
    # Reject legacy short, octal and hexadecimal numeric host syntax.
    for part in h.split('.'):
      if part.startsWith("0x") and part.len > 2 and part[2..^1].allCharsInSet(HexDigits): continue
      if not part.allCharsInSet(Digits): return false
    return true

proc checkPublicResolution*(host: string) =
  let addresses = getAddrInfo(host, Port(443), AF_UNSPEC)
  defer: freeAddrInfo(addresses)
  var entry = addresses
  if entry.isNil: raise newException(IOError, "No addresses for " & host)
  while entry != nil:
    if isPrivateHost(getAddrString(entry.ai_addr)):
      raise newException(IOError, "Refusing private address for " & host)
    entry = entry.ai_next
