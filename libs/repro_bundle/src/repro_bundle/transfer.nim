## Downloads for `repro bundle restore` (Workspace-Bundles.md §7 step 2,
## §7.1): parallel curl transfers, https:// or file:// only, and a private
## source's bearer token sent to the source's own host and never across a
## redirect.
##
## Every transfer is made in two steps. The first asks the source itself,
## with the token when there is one, and follows no redirect. A transfer the
## source answers with a redirect (an asset store's signed URL) is then made
## again, to the location curl reports, with no token and no other header:
## the token is never handed to a host it was not issued for, by
## construction rather than by curl's own redirect rules. The location must
## be https://, and the second transfer follows further redirects to
## https:// only (`CurlProtocols`).
##
## The token reaches curl only in the config it reads from its standard
## input (`-K -`), never on its command line, and no message names it.

import std/[strutils, tables]
import ./exec

const CurlProtocols* = ["--proto", "=https,file", "--proto-redir", "=https"]
  ## Every bundle download: https:// or file:// only, and a redirect only to
  ## https://, so a server cannot downgrade a transfer to plain http
  ## (https://curl.se/docs/manpage.html#--proto).

const TokenVariable* = "REPRO_BUNDLE_TOKEN"

const BearerTokenChars* = {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '-', '.', '_',
  '~', '+', '/', '='}
  ## RFC 6750's `b64token` characters: every token a bundle source issues
  ## (a GitHub installation token, an R2 API token) is made of them, and
  ## nothing in one can end a curl config value or a header.

proc tokenProblem*(token: string): string =
  ## "" when `token` is usable as a bearer token, otherwise why not, never
  ## quoting the token itself.
  if token.len == 0:
    return "the token is empty"
  for i, c in token:
    if c notin BearerTokenChars:
      return "the token holds a character outside RFC 6750's token " &
        "characters at offset " & $i & " of " & $token.len
  ""

proc curlQuote*(value: string): string =
  ## `value` as a double-quoted string in curl's `-K` config syntax: `\\`
  ## and `"` escaped. A control character is refused rather than escaped:
  ## no legitimate URL, path or header holds one, and an unescaped newline
  ## would end the value and start a directive of the caller's choosing
  ## (Workspace-Bundles.md §7 step 2). The refusal names the character's
  ## position, never the value: on the publish side the value can be a
  ## credential (`authConfig`), such as a secret read with a trailing newline.
  result = "\""
  for i, c in value:
    case c
    of '\\', '"':
      result.add('\\')
      result.add(c)
    of '\0' .. '\x1f', '\x7f':
      bundleFail("refusing a curl config value with the control character " &
        ($c).escape & " at offset " & $i & " of " & $value.len)
    else:
      result.add(c)
  result.add('"')

proc downloadConfig*(urls: seq[tuple[url, dest: string]]): string =
  ## The `curl -K -` config for `urls`: one url/output pair per transfer,
  ## every value quoted by `curlQuote`.
  for (url, dest) in urls:
    result.add("url = " & curlQuote(url) & "\noutput = " & curlQuote(dest) &
      "\n")

proc hostOf(url: string): string =
  ## The scheme and authority of `url`, for messages: a redirect location
  ## may carry a signed query, which is a credential of its own.
  let scheme = url.find("://")
  if scheme < 0: return "?"
  let rest = url[scheme + 3 .. ^1]
  var stop = rest.len
  for c in ['/', '?', '#']:
    let at = rest.find(c)
    if at >= 0 and at < stop: stop = at
  url[0 ..< scheme + 3] & rest[0 ..< stop]

const WriteOut = "%{exitcode}\t%{http_code}\t%{redirect_url}\t" &
  "%{filename_effective}\n"

proc download*(urls: seq[tuple[url, dest: string]]; parallel: int;
               token = ""; headers: seq[string] = @[]; source = "") =
  ## Parallel `curl` transfers. curl honours HTTPS_PROXY and the system CA
  ## bundle (SSL_CERT_FILE), which the session needs. Only https:// and
  ## file:// are fetched, and a redirect only to https:// (`CurlProtocols`).
  ## `token`, when given, and `headers` go to the URLs as given and never to
  ## a redirect's location (see the module comment). `source` names the
  ## bundle source in a refusal.
  if urls.len == 0: return
  if token.len > 0:
    let problem = tokenProblem(token)
    if problem.len > 0: bundleFail("refusing " & TokenVariable & ": " & problem)
  var cfg = ""
  if token.len > 0:
    cfg.add("header = " & curlQuote("Authorization: Bearer " & token) & "\n")
  for h in headers:
    cfg.add("header = " & curlQuote(h) & "\n")
  cfg.add(downloadConfig(urls))
  var urlOf = initTable[string, string]()
  for (url, dest) in urls: urlOf[dest] = url
  # --globoff: a URL reaches curl as itself, never as a `{a,b}` or `[1-9]`
  # pattern that fans out into transfers the manifest does not name. No
  # --fail and no --location: each transfer's outcome is judged below.
  let curl = requireExe("curl")
  let r = runTool(curl, @["-sS", "--globoff", "--retry", "3"] &
    @CurlProtocols & @["--parallel", "--parallel-max", $max(1, parallel),
    "-w", WriteOut, "-K", "-"], stdinData = cfg)
  var redirects: seq[tuple[url, dest: string]]
  var failures: seq[string]
  var denied = false
  var seen = 0
  for line in r.output.splitLines():
    let f = line.split('\t')
    if f.len != 4: continue
    inc seen
    let (exitCode, status, location, dest) = (f[0], f[1], f[2], f[3])
    let url = urlOf.getOrDefault(dest, dest)
    let code = (try: parseInt(status) except ValueError: 0)
    if exitCode != "0":
      failures.add(url & ": curl error " & exitCode)
    elif code in 300 .. 399:
      if location.len == 0:
        failures.add(url & ": HTTP " & status & " with no location")
      elif not location.toLowerAscii().startsWith("https://"):
        failures.add(url & ": redirected to " & hostOf(location) &
          ", which is not https://")
      else:
        redirects.add((location, dest))
    elif code == 0 and url.toLowerAscii().startsWith("file://"):
      discard
    elif code notin 200 .. 299:
      failures.add(url & ": HTTP " & status)
      if code in [401, 403, 404]: denied = true
  if failures.len == 0 and (seen != urls.len or r.code != 0):
    failures.add("curl exited " & $r.code & ": " & r.errors.strip())
  if failures.len > 0:
    var msg = "cannot download " & (if source.len > 0: "from " & source
                                    else: "the bundle") & ":\n  " &
      failures[0 ..< min(failures.len, 5)].join("\n  ")
    if denied:
      msg.add(if token.len > 0: "\nthe source refused the token given in " &
                TokenVariable & " or --token-fd"
              else: "\na private source needs a token: " & TokenVariable &
                " or --token-fd")
    bundleFail(msg)
  if redirects.len > 0:
    # The redirected transfers: no token, no header, https:// only.
    let again = runTool(curl, @["-fsSL", "--globoff", "--retry", "3"] &
      @CurlProtocols & @["--parallel", "--parallel-max", $max(1, parallel),
      "-K", "-"], stdinData = downloadConfig(redirects))
    if again.code != 0:
      var hosts: seq[string]
      for (u, _) in redirects:
        let h = hostOf(u)
        if h notin hosts: hosts.add(h)
      bundleFail("cannot download " & (if source.len > 0: "from " & source
                                        else: "the bundle") &
        ": the redirected transfers to " & hosts.join(", ") &
        " failed (curl exit " & $again.code & "): " & again.errors.strip())

proc readTokenFd*(fd: int): string =
  ## The token the descriptor `fd` carries, read to its end once, with one
  ## trailing newline dropped.
  var f: File
  if fd < 0 or not open(f, FileHandle(fd), fmRead):
    bundleFail("cannot read the token from descriptor " & $fd)
  try:
    result = f.readAll()
  except IOError as e:
    bundleFail("cannot read the token from descriptor " & $fd & ": " & e.msg)
  finally:
    f.close()
  if result.endsWith("\n"): result.setLen(result.len - 1)
  if result.endsWith("\r"): result.setLen(result.len - 1)

proc bundleToken*(tokenFd: int; envToken: string): string =
  ## The bearer token a restore uses (Workspace-Bundles.md §7.1): read from
  ## `tokenFd` when it is not negative, else `envToken` (the caller's
  ## `REPRO_BUNDLE_TOKEN`), else none. Both at once is refused: neither can
  ## be preferred safely.
  if tokenFd >= 0 and envToken.len > 0:
    bundleFail("refusing both " & TokenVariable & " and --token-fd: give " &
      "the token one way")
  result = (if tokenFd >= 0: readTokenFd(tokenFd) else: envToken)
  if result.len > 0 or tokenFd >= 0:
    let problem = tokenProblem(result)
    if problem.len > 0:
      bundleFail("refusing the bundle token: " & problem)

const FetchShell* = """
# fetch URL DEST AUTH [ACCEPT]: one transfer to URL, with the bearer token
# in $TOKEN when AUTH is 1 and ACCEPT as its Accept header, following no
# redirect; a redirect's https:// location is then fetched in a second
# transfer with neither (Workspace-Bundles.md §7.1). The token reaches curl
# in the config on its standard input, never on its command line.
fetch() {
  local loc
  loc=$({ if [ "$3" = 1 ] && [ -n "${TOKEN:-}" ]; then printf 'header = "Authorization: Bearer %s"\n' "$TOKEN"; fi
          if [ -n "${4:-}" ]; then printf 'header = "Accept: %s"\n' "$4"; fi; } \
        | curl -fsS --globoff --retry 3 $CURL_PROTO -K - -o "$2" -w '%{redirect_url}' -- "$1") || return 1
  [ -n "$loc" ] || return 0
  case "$loc" in
    [Hh][Tt][Tt][Pp][Ss]://*) ;;
    *) echo "refusing a redirect of $1 that is not to https://" >&2; return 1 ;;
  esac
  curl -fsSL --globoff --retry 3 $CURL_PROTO -o "$2" -- "$loc"
}
"""
  ## The same two-step transfer for the shell entry points (restore.sh and
  ## the line `repro bundle setup-script` prints). `CURL_PROTO` and `TOKEN`
  ## are theirs; the token is checked against `BearerTokenChars` before it is
  ## used, so it cannot end the quoted header.

const TokenShell* = """
# The bearer token, from --token-fd=N or $REPRO_BUNDLE_TOKEN, never both; it
# leaves the environment at once, so no child but curl's config sees it.
# On a refusal, TOKEN_ERR says why.
read_token() {
  TOKEN="${REPRO_BUNDLE_TOKEN:-}"; unset REPRO_BUNDLE_TOKEN; TOKEN_ERR=""
  if [ -n "${TOKEN_FD:-}" ]; then
    [ -z "$TOKEN" ] || { TOKEN_ERR="refusing both REPRO_BUNDLE_TOKEN and --token-fd: give the token one way"; return 1; }
    case "$TOKEN_FD" in *[!0-9]*) TOKEN_ERR="--token-fd takes a descriptor number"; return 1 ;; esac
    IFS= read -r -d '' TOKEN <&"$TOKEN_FD"; TOKEN="${TOKEN%$'\n'}"; TOKEN="${TOKEN%$'\r'}"
    [ -n "$TOKEN" ] || { TOKEN_ERR="the token read from descriptor $TOKEN_FD is empty"; return 1; }
  fi
  case "$TOKEN" in *[!A-Za-z0-9._~+/=-]*) TOKEN_ERR="refusing the bundle token: it holds a character outside RFC 6750's token characters"; TOKEN=""; return 1 ;; esac
  return 0
}
"""
