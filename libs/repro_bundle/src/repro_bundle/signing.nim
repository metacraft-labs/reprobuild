## Signed bundle pointers (Workspace-Bundles.md §7.2): `latest.json` and
## `restore.sh` are signed with the publisher's OpenSSH key
## (`ssh-keygen -Y sign`, namespace `repro-bundle`) and verified, given the
## publisher's public keys, before anything they name is fetched or run.
##
## OpenSSH is the verifier because a setup script has to check `restore.sh`
## before any `repro` exists on the machine, with what the image already
## carries; `ssh-keygen -Y` (OpenSSH >= 8.1) is there wherever `git` is. The
## namespace keeps a bundle signature from being taken for any other kind
## (a git commit signature, say), and the other way round.

import std/[os, strutils]
import ./exec

const
  SignatureNamespace* = "repro-bundle"
  SignerPrincipal* = "repro-bundle"
    ## The one identity every allowed signer is listed under: the keys
    ## themselves are the trust, not a name.
  SignatureSuffix* = ".sig"

proc signerKeyLines*(keysText: string): seq[string] =
  ## The public keys of a `--signer-keys` file: one OpenSSH public key per
  ## line (`<type> <base64> [comment]`), blank lines and `#` comments
  ## skipped. Only the type and the key are kept. A line that is not a key
  ## is refused rather than skipped, so a mangled file cannot quietly trust
  ## nothing it meant to.
  for raw in keysText.splitLines():
    let line = raw.strip()
    if line.len == 0 or line.startsWith("#"): continue
    let fields = line.splitWhitespace()
    if fields.len < 2 or not (fields[0].startsWith("ssh-") or
        fields[0].startsWith("ecdsa-") or fields[0].startsWith("sk-")) or
        not fields[0].allCharsInSet(Letters + Digits + {'-', '.', '@'}) or
        not fields[1].allCharsInSet(Letters + Digits + {'+', '/', '='}):
      bundleFail("refusing the signer key line " & line.escape &
        ": expected an OpenSSH public key, `<type> <base64> [comment]`")
    result.add(fields[0] & " " & fields[1])
  if result.len == 0:
    bundleFail("the signer keys name no public key")

proc allowedSigners*(keys: seq[string]): string =
  ## `ssh-keygen -Y verify`'s allowed-signers file for `keys`, each limited
  ## to the bundle namespace.
  for k in keys:
    result.add(SignerPrincipal & " namespaces=\"" & SignatureNamespace &
      "\" " & k & "\n")

proc signFile*(keyFile, path: string) =
  ## Write `<path>.sig`, the signature of `path` by the private key in
  ## `keyFile`.
  if not fileExists(keyFile):
    bundleFail("no signing key at " & keyFile)
  removeFile(path & SignatureSuffix)
  let r = runTool(requireExe("ssh-keygen"), ["-q", "-Y", "sign", "-f",
    keyFile, "-n", SignatureNamespace, path])
  if r.code != 0 or not fileExists(path & SignatureSuffix):
    bundleFail("cannot sign " & path & " with " & keyFile & ": " &
      r.errors.strip())

proc verifySignature*(data, signature: string; keys: seq[string];
                      scratch, what: string) =
  ## Refuse unless `signature` (the bytes of a `.sig` file) is a signature
  ## of `data` in the bundle namespace by one of `keys`. `scratch` is a
  ## private directory the allowed-signers file and the signature go into;
  ## `what` names the file in the refusal.
  if signature.len == 0:
    bundleFail("refusing " & what & ": it carries no signature (" & what &
      SignatureSuffix & "), and signer keys were given")
  let allowed = scratch / "allowed-signers"
  let sig = scratch / "signature"
  writeFile(allowed, allowedSigners(keys))
  writeFile(sig, signature)
  defer:
    removeFile(allowed)
    removeFile(sig)
  let r = runTool(requireExe("ssh-keygen"), ["-Y", "verify", "-f", allowed,
    "-I", SignerPrincipal, "-n", SignatureNamespace, "-s", sig],
    stdinData = data)
  if r.code != 0:
    bundleFail("refusing " & what & ": its signature does not verify " &
      "against the signer keys (" & (r.errors & r.output).strip() & ")")

const VerifyShell* = """
# verify_sig DATA SIG SIGNERS: ssh-keygen -Y verify in the bundle namespace.
verify_sig() {
  [ -s "$2" ] || return 1
  ssh-keygen -Y verify -f "$3" -I repro-bundle -n repro-bundle -s "$2" < "$1" >/dev/null 2>&1
}
# allowed_signers KEYS OUT: the allowed-signers file for a --signer-keys file.
allowed_signers() {
  local t k rest n=0
  : > "$2" || return 1
  while read -r t k rest; do
    case "$t" in ''|'#'*) continue ;; esac
    case "$t" in ssh-*|ecdsa-*|sk-*) ;; *) return 1 ;; esac
    case "$t$k" in *[!A-Za-z0-9.@+/=-]*) return 1 ;; esac
    [ -n "$k" ] || return 1
    printf 'repro-bundle namespaces="repro-bundle" %s %s\n' "$t" "$k" >> "$2"; n=$((n + 1))
  done < "$1"
  [ "$n" -gt 0 ]
}
"""
  ## The same check for the shell entry points (restore.sh and the line
  ## `repro bundle setup-script` prints), which run before any `repro`.
