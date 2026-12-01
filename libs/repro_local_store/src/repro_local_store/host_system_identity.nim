## The identity of the operating-system files a portable record does not
## name one by one.
##
## Some reads land in system files that are neither under a logical root of
## the checkout nor content-addressed: `%SystemRoot%` on Windows; the sealed
## system volume and the OS cryptex on macOS. Naming each such file would make
## every record depend on the exact system build anyway, and hashing them all
## would be slow, so a record leaves those reads out and binds the system's
## build identity instead, in its portable weak fingerprint, through
## `canonicalText`. Two hosts whose identities differ in any field then never
## share a record.
##
## This module holds the shape of that identity, its field names, and its
## one canonical spelling. Each platform supplies a reader: it reads the
## fields in a fixed order, says which system paths the identity covers, and
## reports the first field it could not read. A record made under an
## identity that is not complete (`isComplete`) is not portable, and its
## diagnostic (`diagnostic`) names the field. The callers, not this module,
## read the identity once per invocation and decide which reads to leave out
## (by `coveredPrefixes` / `excludedPrefixes`).

type
  HostSystemPlatform* = enum
    hspWindows = "windows"
    hspMacos = "macos"

  HostSystemIdentity* = object
    ## The system build identity of one host.
    platform*: HostSystemPlatform
    fields*: seq[(string, string)]
      ## Name and value, in the reader's fixed order (the constants below).
      ## Values are spelled as the reader states: integers in decimal,
      ## strings exactly as the system stores them (no trimming, no case
      ## change). A value that is legitimately absent on a host is a present
      ## value with its own spelling (`MacNoCryptex`), never a missing field.
    coveredPrefixes*: seq[string]
      ## The absolute system paths the platform's classifier starts from, as
      ## the reader found them on this host. Data for the classifier only:
      ## whether a given path is covered is decided by the platform's
      ## `HostSystemPathClassifier`, never by comparing against these lists,
      ## because a path spelled under a covered prefix can resolve outside
      ## it (a symbolic link on the sealed volume into the data volume), and
      ## a covered location can sit under an excluded one.
    excludedPrefixes*: seq[string]
      ## Paths beneath a covered prefix that are NOT covered (on macOS, every
      ## firmlink listed in `/usr/share/firmlinks`, and `/System/Volumes`),
      ## again data for the classifier.
      ##
      ## Neither list is in `canonicalText`. Which paths are covered follows
      ## from the system build the fields name (`%SystemRoot%`; the sealed
      ## volume's own firmlink list), so two hosts with equal fields cover
      ## the same paths.
    missingField*: string
      ## Empty when every field was read. Otherwise the field that could not
      ## be read, or the check that failed (`sealed`, `sip-fs`). A failed
      ## check is reported here, never as a field whose value says it failed.
    missingReason*: string
      ## Why `missingField` could not be read, e.g. `RegGetValueW failed (2)`.

  HostSystemIdentityReader* = proc(): HostSystemIdentity {.gcsafe, raises: [].}
    ## Reads the identity. It must start no process, and it must not raise:
    ## a failure is reported through `missingField` and `missingReason`.
    ## A caller must take the reader as a parameter, so a test can supply one
    ## that moves one field at a time, and must treat a nil reader as no
    ## identity: every record whose reads it would cover is not portable.

  HostSystemPathClassifier* = proc(identity: HostSystemIdentity;
                                   path: string): bool {.gcsafe, raises: [].}
    ## Whether a read of the absolute `path` is covered by `identity`, so the
    ## record leaves it out. Each platform supplies one beside its reader.
    ## It classifies where the path RESOLVES, and through which links, not
    ## how it is spelled, and answers false whenever it cannot tell (fail
    ## closed: the read is then classified as any other path). A nil
    ## classifier covers nothing.
    ##
    ## It answers for an identity that is not complete too, so a diagnostic
    ## can say which field a covered read needed. A caller leaves a covered
    ## read out ONLY when `isComplete(identity)`; otherwise the record is
    ## not portable, naming `diagnostic(identity)`.

const
  IdentityDomain* = "reprobuild.host-system-identity.v1"
    ## The first line of `canonicalText`. A change to the encoding, the field
    ## set or a field's spelling changes this tag.

  # Windows: `HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion` values read
  # with `RegGetValueW`, then the native machine from `IsWow64Process2`.
  WinCurrentMajorVersionNumber* = "CurrentMajorVersionNumber"
  WinCurrentMinorVersionNumber* = "CurrentMinorVersionNumber"
  WinCurrentBuildNumber* = "CurrentBuildNumber"
  WinUBR* = "UBR"
  WinEditionID* = "EditionID"
  WinInstallationType* = "InstallationType"
  WinNativeMachine* = "NativeMachine"
  WinMachineX64* = "x64"
  WinMachineArm64* = "arm64"
    ## The two values of `WinNativeMachine` (`IMAGE_FILE_MACHINE_AMD64` and
    ## `IMAGE_FILE_MACHINE_ARM64`). Any other machine is a missing field.

  WindowsFieldOrder* = [WinCurrentMajorVersionNumber,
    WinCurrentMinorVersionNumber, WinCurrentBuildNumber, WinUBR, WinEditionID,
    WinInstallationType, WinNativeMachine]

  # macOS.
  MacProductBuildVersion* = "ProductBuildVersion"
  MacOsCryptexProductBuildVersion* = "os-cryptex-ProductBuildVersion"
  MacKernOsVersion* = "kern.osversion"
  MacArchitecture* = "arch"
  MacSealed* = "sealed"
  MacSipFs* = "sip-fs"
  MacNoCryptex* = "none"
    ## The value of `MacOsCryptexProductBuildVersion` on a release that has
    ## no OS cryptex (macOS 11 and 12).
  MacFirmlinksCheck* = "firmlinks"
    ## The `missingField` when `/usr/share/firmlinks` cannot be read: a
    ## check, not a field, so it is not in `MacosFieldOrder`, and the
    ## classifier then covers nothing.
  MacArchArm64* = "arm64"
  MacArchX86_64* = "x86_64"
    ## The two values of `MacArchitecture`.

  MacosFieldOrder* = [MacProductBuildVersion, MacOsCryptexProductBuildVersion,
    MacKernOsVersion, MacArchitecture, MacSealed, MacSipFs]

proc escaped(text: string): string =
  ## `\`, `=`, line feed and carriage return escaped, so neither a name nor a
  ## value can end its own line or field early and forge another.
  result = newStringOfCap(text.len)
  for c in text:
    case c
    of '\\': result.add("\\\\")
    of '=': result.add("\\=")
    of '\n': result.add("\\n")
    of '\r': result.add("\\r")
    else: result.add(c)

func fieldsInOrder(identity: HostSystemIdentity): bool =
  ## Whether `fields` names exactly the platform's fields, in its order.
  template matches(order: openArray[string]): bool =
    block:
      var ok = identity.fields.len == order.len
      if ok:
        for i, name in order:
          if identity.fields[i][0] != name:
            ok = false
            break
      ok
  case identity.platform
  of hspWindows: matches(WindowsFieldOrder)
  of hspMacos: matches(MacosFieldOrder)

func isComplete*(identity: HostSystemIdentity): bool =
  ## Whether every field was read, and the fields are exactly the platform's
  ## in its order, so records made under it may be portable.
  identity.missingField.len == 0 and identity.fieldsInOrder()

func diagnostic*(identity: HostSystemIdentity): string =
  ## Why records made under `identity` are not portable; "" when complete.
  if identity.missingField.len > 0:
    result = "host system identity field " & identity.missingField &
      " could not be read"
    if identity.missingReason.len > 0:
      result.add(": " & identity.missingReason)
  elif not identity.fieldsInOrder():
    result = "host system identity does not name the " & $identity.platform &
      " fields in their order"

proc canonicalText*(identity: HostSystemIdentity): string =
  ## The one spelling bound into a portable weak fingerprint: the domain
  ## line, `platform=<platform>`, then `<name>=<value>` per field in order,
  ## each line ending in `\n`, with names and values escaped.
  result = IdentityDomain & "\n"
  result.add("platform=" & $identity.platform & "\n")
  for (name, value) in identity.fields:
    result.add(escaped(name) & "=" & escaped(value) & "\n")
