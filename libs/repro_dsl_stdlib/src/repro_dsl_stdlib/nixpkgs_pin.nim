## The catalog's canonical nixpkgs pin, named once.
##
## Every stdlib catalog entry provisioned through a ``nixpkgs#`` selector
## resolves against one coherent nixpkgs snapshot, so the Nix CI gate can probe
## the whole catalog against a single flake input. Until the DSL accepted an
## expression in a provisioning setter, "one snapshot" could only be expressed
## by pasting the same two strings into every entry — 274 copies of each — and
## policing the duplication with a test that grepped for the literal text.
##
## That test (``t_smoke_catalog_audit_m29``) was doing real work: a hand-edited
## file that forgot to bump in lockstep is exactly the failure it caught. But it
## could only ever detect divergence after the fact. Referencing a const makes
## the divergence unrepresentable for every entry that uses it, which is the
## stronger guarantee — and it turns the audit's job from "are these 274 strings
## still equal" into the much smaller "does every entry use the const".
##
## ## Bumping the snapshot
##
## Change both values here, together. They are a pair: the rev names the commit
## and the narHash pins its content, and a mismatched pair fails at realization
## with a hash error rather than at compile time.
##
## ## Per-package divergence
##
## An entry that must pin elsewhere writes its own literals instead of importing
## this module — see ``accountsservice``, which is held at release-24.11 for an
## ABI reason documented both in that file and in the audit's exemption list.
## Diverging is meant to be possible; it is meant to be *deliberate and
## visible*, which a literal in the entry alongside a comment achieves and a
## silently stale copy of a shared string does not. ``NodeNixpkgsRev`` below is
## the one divergence shared by several entries (``node``, ``npm``, ``npx``),
## so it is named here once rather than pasted into each of them.

const
  CanonicalNixpkgsRev* = "addf7cf5f383a3101ecfba091b98d0a1263dc9b8"
    ## The nixpkgs commit every ``nixpkgs#`` catalog entry resolves against,
    ## unless it is a documented exemption.

  CanonicalNixpkgsNarHash* = "sha256-hM20uyap1a0M9d344I692r+ik4gTMyj60cQWO+hAYP8="
    ## The NAR hash of the tree at ``CanonicalNixpkgsRev``. Bump with the rev.

  NodeNixpkgsRev* = "505a3d0ea1cff0c36bfe65abd7497257969d9071"
    ## The nixpkgs commit (nixos-26.05) the ``nixpkgs#nodejs`` arms of
    ## ``node``, ``npm`` and ``npx`` resolve against instead of
    ## ``CanonicalNixpkgsRev``. At this commit ``nodejs`` is 24.22.3, built
    ## with brotli 1.2.1; the canonical pin's ``nodejs`` is 22.21.1, built
    ## with brotli 1.1.0. The three packages are listed in the audit's
    ## ``CanonicalPinExemptions``.
    ##
    ## REMOVE this pin, and the three exemptions, when ``CanonicalNixpkgsRev``
    ## moves to a commit whose ``nodejs`` is built with brotli 1.2.1 or newer:
    ## the three arms then go back to ``CanonicalNixpkgsRev``.

  NodeNixpkgsNarHash* = "sha256-e0jogXX42wvpUDI79vi/0GgBs1K/xAJu6daHdp/55ac="
    ## The NAR hash of the tree at ``NodeNixpkgsRev``. Bump with the rev,
    ## and remove with it.
