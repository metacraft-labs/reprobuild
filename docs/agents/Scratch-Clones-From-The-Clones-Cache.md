# Scratch Clones That Borrow From the Clones Cache

Sometimes you need a clone of your own outside any workspace: a throwaway
checkout for a heavy build on a shared host, or a clean tree to bisect in. On
a host where Reprobuild already keeps a clones cache, you can keep that clone
small by borrowing objects from the cache with `git clone --reference`. Do it
with the recipe on this page. The obvious command fails.

## Find the cache entry

```sh
repro workspace shared-clones root
```

prints the cache root, for example `~/.cache/reprobuild/clones`. The entry for
a repository is `<root>/<host>/<owner>/<repo>.git`, so
`https://github.com/example-org/example` is
`<root>/github.com/example-org/example.git`.

## The recipe

Add `--filter=blob:none` to the clone:

<!-- scratch-clone-recipe: clone -->
```sh
git clone --filter=blob:none --reference "$CACHE" "$URL" "$DIR"
```

For a submodule, give `git submodule update` the same filter:

<!-- scratch-clone-recipe: submodule -->
```sh
git -C "$DIR" submodule update --init --filter=blob:none --reference "$CACHE" "$SUBMODULE_PATH"
```

Here `$CACHE` is the cache entry of the repository being cloned (for a
submodule, of the submodule's repository), `$URL` its upstream URL, `$DIR`
the new clone, and `$SUBMODULE_PATH` the submodule's path in the
superproject. Later `git fetch` and `git pull` in the clone work as usual.

The clone keeps the cache as an alternate (`.git/objects/info/alternates`),
which is what keeps it small. That also makes it depend on the cache; see
below.

## Why the plain command fails

Without the filter, the clone fails before it writes a working tree:

```
$ git clone --reference "$CACHE" "$URL" "$DIR"
fatal: pack has 29 unresolved deltas
fatal: fetch-pack: invalid index-pack output
```

`git submodule update --init --reference "$CACHE"` fails the same way.

The cache is healthy. It is a *blobless* partial clone (`git clone
--filter=blob:none`): it holds every commit and tree, but only the file
contents (blobs) that something has asked for. Every other blob is a promise
that the cache can fetch it from upstream later.

`--reference` tells the new clone to treat everything the cache holds as
already present. The clone therefore tells upstream that it has the cache's
commits, and upstream sends only what is newer. To save bandwidth, upstream
sends a *thin pack*: a changed file arrives as a delta against its previous
version, and that previous version is a blob of a commit the clone claimed to
have. The cache only promises that blob. The new clone has no partial-clone
remote of its own, so it cannot fetch the base, and `index-pack` gives up.
Whether a given clone hits this depends on how far upstream has moved past the
cache, so the plain command can work one day and fail the next.

`--filter=blob:none` makes the new clone a partial clone itself, with `origin`
as its promisor remote. Upstream then sends no blobs in the clone's pack, only
commits and trees, and every base those are thin against is a commit or
tree the cache holds, so nothing in the pack depends on a blob the cache only
promises.
The checkout then fetches the blobs it needs and cannot find in the cache
directly from `origin`, asking for them by name instead of negotiating against
the cache's commits.

## What the clone does and does not get

- **It borrows every object the cache holds.** That is all commits and
  trees, most of a repository's history, and the blobs something has already
  asked the cache for. The cache does not fetch on the clone's behalf, so a
  blob it only promises is downloaded from upstream when the checkout or a
  later command reads it.
- **`origin` keeps the filter.** Later fetches are blobless too: they bring
  commits and trees, and blobs arrive on demand as above, so a fetch never
  receives a delta against a blob the cache only promises.
- **It is not registered with the cache.** Reprobuild registers the
  checkouts it creates, so that cache maintenance keeps the objects they need.
  It does not know about a scratch clone, and git does not fetch a commit
  again once the cache has dropped it: `git log` then fails with `Could not
  read <commit>`. See the next section.

## Keeping the clone

The recipe is for a clone you use for one task and then delete. To keep one
longer, stop borrowing: copy the borrowed commits and trees into the clone and
remove the alternate.

<!-- scratch-clone-recipe: detach -->
```sh
git -C "$DIR" repack -a -d
rm "$DIR/.git/objects/info/alternates"
```

This is what `git clone --dissociate` does. Blobs stay promised by `origin`,
so the detached clone is still a blobless clone of upstream, and it no longer
depends on the cache.

Use this page for clones outside a workspace only. Checkouts inside a
workspace are created by `repro`, which links them to the cache itself.
