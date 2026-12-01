## The host system identity of the platform this process runs on, with the
## classifier that says which paths it covers.
##
## A portable record leaves out the reads the identity covers and binds the
## identity in their place (`computePortableFingerprint`'s `hostIdentity`
## and `hostClassifier`). Each platform supplies its own reader and
## classifier; this is the one place that picks them, so a caller that
## wires portable caching never names a platform. A platform with no reader
## yet gets no identity and no classifier: nothing is covered there, and its
## system reads keep a record on its host, as they always have.

import ./host_system_identity
import ./host_system_identity_macos
import ./host_system_identity_windows

export host_system_identity

proc hostSystemBindingHere*(): tuple[identity: HostSystemIdentity,
                                     classifier: HostSystemPathClassifier]
                           {.gcsafe, raises: [].} =
  ## Reads this host's identity once (a few system calls, no process) and
  ## returns it with its classifier. Read it once per run: the identity of
  ## the running OS does not change under a build, and every record and
  ## every lookup of that run must use the same one.
  when defined(macosx):
    (readMacosSystemIdentity(), HostSystemPathClassifier(macosSystemPathCovered))
  elif defined(windows):
    (readWindowsSystemIdentity(),
      HostSystemPathClassifier(windowsSystemPathCovered))
  else:
    (HostSystemIdentity(), HostSystemPathClassifier(nil))
