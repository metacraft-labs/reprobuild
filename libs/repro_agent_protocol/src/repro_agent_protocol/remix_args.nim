## The arguments of the Remix operations, as a plan has to write them
## (`spec/ReproOS-Agent-Integration-Protocol.md` §"Remix operations").
##
## A registry is named by its origin and an account by its `PrincipalId`,
## in one spelling each, so what the user approves says where a release
## goes. A name that something else resolves (a registry's short name, a
## display name, `127.1` for an address) is refused at submission.

import std/strutils

import ./types

const
  CaptureNameArgs* = ["name", "version", "license"]
    ## All of them or none: with them `remix.capture` makes a release that
    ## a registry can take, without them it keeps the local draft.
  SubmitArgs* = ["release", "registry", "account", "name", "version",
                 "license", "credential"]
  MaxRegistryHost = 253

proc isHexId*(s: string): bool =
  ## 64 lower-case hex digits.
  s.len == 64 and s.allCharsInSet({'0'..'9', 'a'..'f'})

proc isRemixName*(s: string): bool =
  ## `<namespace>/<slug>`, each `[a-z0-9][a-z0-9._-]*`, at most 256
  ## characters in all.
  let parts = s.split('/')
  if parts.len != 2 or s.len > 256:
    return false
  for p in parts:
    if p.len == 0 or p[0] notin {'a'..'z', '0'..'9'} or
        not p.allCharsInSet({'a'..'z', '0'..'9', '.', '_', '-'}):
      return false
  true

proc isPlainText(s: string): bool =
  ## Printable ASCII with single inner spaces, as a release writes it.
  s.len in 1 .. 256 and s.allCharsInSet({' ' .. '~'}) and s[0] != ' ' and
    s[^1] != ' ' and "  " notin s

proc isPort(s: string): bool =
  s.len in 1 .. 5 and s.allCharsInSet(Digits) and s[0] != '0' and
    parseInt(s) <= 65535

proc isDnsName(host: string): bool =
  ## Lower case, two or more whole labels (one label would be completed by
  ## the machine's search domains), and a last label that begins with a
  ## letter, so no spelling of an address is a name.
  if host.len == 0 or host.len > MaxRegistryHost:
    return false
  let labels = host.split('.')
  for l in labels:
    if l.len notin 1 .. 63 or l[0] == '-' or l[^1] == '-' or
        not l.allCharsInSet({'a'..'z', '0'..'9', '-'}):
      return false
  labels.len >= 2 and labels[^1][0] in {'a'..'z'}

proc isRegistryOrigin*(s: string): bool =
  ## `https://<host>[:<port>]` with a DNS name, or
  ## `http://127.0.0.1:<port>` / `http://[::1]:<port>` for a registry on
  ## this machine. No path, query, fragment or user name, and no port that
  ## the scheme already means.
  for local in ["http://127.0.0.1", "http://[::1]"]:
    if s.startsWith(local & ":"):
      let port = s[local.len + 1 .. ^1]
      return isPort(port) and port != "80"
  const Https = "https://"
  if not s.startsWith(Https):
    return false
  let rest = s[Https.len .. ^1]
  let colon = rest.find(':')
  if colon < 0:
    return isDnsName(rest)
  let port = rest[colon + 1 .. ^1]
  isDnsName(rest[0 ..< colon]) and isPort(port) and port != "443"

proc checkRemixArgs*(op: Operation) =
  ## Refuse (`malformed`) a Remix operation whose arguments are not in the
  ## one form the specification gives them. Other operations pass.
  proc malformed(what: string) {.noreturn.} =
    refuse(arMalformed, $op.kind & ": " & what)
  proc checkName() =
    if not isRemixName(op.arg("name")):
      malformed("name is not <namespace>/<slug>")
    if op.arg("name").startsWith("local/"):
      malformed("the namespace \"local\" is for drafts on this machine")
    if not isPlainText(op.arg("version")) or ' ' in op.arg("version"):
      malformed("version is not printable ASCII without spaces")
    if not isPlainText(op.arg("license")):
      malformed("license is not printable ASCII with single inner spaces")
  if op.kind notin {okRemixCapture, okRemixSubmit}:
    return
  for i, a in op.args:
    for j in 0 ..< i:
      if op.args[j].name == a.name:
        malformed("argument " & a.name.escape & " is given twice")
  case op.kind
  of okRemixCapture:
    var given = 0
    for name in CaptureNameArgs:
      if op.hasArg(name):
        inc given
    if given == 0:
      return
    if given != CaptureNameArgs.len:
      malformed("name, version and license come together")
    checkName()
  of okRemixSubmit:
    for a in op.args:
      if a.name notin SubmitArgs:
        malformed("unknown argument " & a.name.escape)
    for name in SubmitArgs:
      if not op.hasArg(name):
        malformed("no " & name)
    if not isHexId(op.arg("release")):
      malformed("release is not a release id")
    if not isRegistryOrigin(op.arg("registry")):
      malformed("registry is not an origin such as https://remix.example.org")
    if not isHexId(op.arg("account")):
      malformed("account is not a PrincipalId")
    checkName()
  else: discard
