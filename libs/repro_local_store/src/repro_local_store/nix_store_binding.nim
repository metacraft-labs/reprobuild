## How a portable record names a Nix store path.
##
## A read under `/nix/store` is under no logical root of the checkout, so on
## its own it makes a portable record non-portable: the record cannot say
## what the consumer must find there. A store path is INPUT-addressed, so its
## name alone is not an identity either: two hosts can hold different bytes
## under the same path. The path's NAR hash is. Once it is known, the record
## can name the path by its basename and bind it by that hash, as one input,
## and the reads, probes and listings that land inside that path are covered
## by the one binding.
##
## This module holds only the types the record writer and the store resolver
## agree on. The record writer asks a `NixStoreResolver` about each store path
## a record observes. For `nsbBound` it writes one input naming the basename,
## identified by the NAR hash, in place of everything observed inside that
## path. Any other answer makes the record non-portable, and the diagnostic
## names the answer and its `detail`.
##
## What the binding does and does not cover:
##
## - Only what lands inside the bound path. The writer classifies an observed
##   path by where it resolves: a symbolic link inside a store path whose
##   target lies elsewhere (in another store path, in `/etc`, in a home
##   directory) is followed, and the read is classified at its target, which
##   is bound on its own or makes the record non-portable. A NAR hash covers
##   a link's target string, not the bytes it points to.
## - The store directory is part of every store path's identity, and store
##   paths embed absolute references to it. Only the default store directory
##   is bound (`DefaultNixStoreDir`); a resolver on a host with any other
##   store directory answers `nsbRefused`.
## - The NAR hash is the one the store's database registered for the path,
##   not one recomputed from the bytes. Bytes corrupted after registration
##   are not detected. That residual is the store's own, shared with every
##   Nix consumer.
## - Derivation files and each output of a multi-output derivation are
##   ordinary store paths, each bound on its own.
##
## Each host calls its own resolver over its own store: the producer when it
## writes the record, the consumer when it verifies one. A consumer that has
## no valid path with the basename, or registered it under another NAR hash,
## does not match the record, so the action runs there.
##
## A nil resolver keeps the rule without bindings: every `/nix/store` path is
## non-portable.

const
  DefaultNixStoreDir* = "/nix/store"
    ## The only store directory a binding is made for.

type
  NixStoreBindingKind* = enum
    nsbBound = "bound"
      ## The path is a valid store path and `narHash` is its registered NAR
      ## hash.
    nsbNotStorePath = "not-a-store-path"
      ## The name is not the basename of a store path (`<hash>-<name>`).
    nsbUnregistered = "unregistered"
      ## The name has a store path's form, but the store holds no valid path
      ## with that basename.
    nsbStoreUnqueryable = "store-unqueryable"
      ## The store could not be asked, for example because the daemon socket
      ## is missing or the query failed.
    nsbRefused = "refused"
      ## The access is not to a store path's tree: the store directory
      ## itself, or a store-internal entry such as `.links`. Also the answer
      ## on a host whose store directory is not `DefaultNixStoreDir`.
      ## `detail` says which.

  NixStoreBinding* = object
    ## The resolver's answer for one store path basename.
    kind*: NixStoreBindingKind
    basename*: string
      ## The basename asked about, `<hash>-<name>`, unchanged. The consumer
      ## finds the path in its own store by it.
    narHash*: string
      ## The NAR hash in SRI form, `sha256-<base64>`, so producer and consumer
      ## compare one spelling byte for byte. A resolver whose store reports
      ## any other spelling (`sha256:<nix32>` from older Nix) does not bind
      ## the path: it answers `nsbRefused` or `nsbStoreUnqueryable`. Set only
      ## for `nsbBound`.
    detail*: string
      ## Human-readable context for a refusal, quoted in the non-portable
      ## diagnostic and by `cache explain`. Empty for `nsbBound`.

  NixStorePrefetch* = proc(storePathBasenames: seq[string]) {.gcsafe,
    raises: [].}
    ## Tells the resolver which basenames are about to be asked, so it can
    ## query the store for all of them at once. Called once per record before
    ## the record is made, and once per lookup before its candidates are
    ## evaluated. It answers nothing: a basename it did not cover is still
    ## resolved when it is asked. A nil prefetch is never called.

  NixStoreResolver* = proc(storePathBasename: string): NixStoreBinding {.
    gcsafe, raises: [].}
    ## Answers for one store path basename (no store directory prefix, no
    ## path beneath it). It must not raise: an error is reported as
    ## `nsbStoreUnqueryable` or `nsbRefused`. It may memoise its answers for
    ## the duration of one build. A path collected and registered again
    ## under another hash during that build keeps its first answer, and the
    ## record is checked against the store again by the next build that
    ## looks it up.
