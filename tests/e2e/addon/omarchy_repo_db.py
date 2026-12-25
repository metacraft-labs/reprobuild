#!/usr/bin/env python3
"""The Omarchy capture's repository databases, rebuilt deterministically
(arch_testbed.restoreOmarchyCapture; spec ReproOS-Add-On-Mode §12.1).

Omarchy's servers are rolling: the databases a capture fetched cannot be
fetched again, while every package and signature it pinned can (the Arch
Linux Archive keeps every Arch package; pkgs.omarchy.org keeps its own). So a
restored capture keeps the pinned packages and rebuilds each repository's
database from exactly them:

  verify <keyring-pkg>... -- <pkg>...
      Extract the OpenPGP keyrings shipped in the pinned keyring packages
      (archlinux-keyring, omarchy-keyring) and check every package against
      its detached signature (<pkg>.sig) with gpgv. Any bad or missing
      signature fails.

  selftest
      An empty repository (a configured repository from which the pinned set
      installs nothing, like multilib) gives a valid, empty, deterministic
      database; a missing package directory counts as empty.

  build <repo> <dir> <out.db> <epoch>
      Run repo-add over the packages in <dir> (with their .sig beside them,
      and --include-sigs, so each entry carries %PGPSIG%), then rewrite the database as a
      normalized tar: members sorted by name, owner/group 0 with no names,
      mtime <epoch>, no pax extended headers, zstd level 19 single-threaded.
      The same packages and the same pinned tools give the same bytes.

Run with the pinned tools on PATH (nix shell --inputs-from <reprobuild>
nixpkgs#pacman nixpkgs#gnupg nixpkgs#zstd). Not a test.
"""
import io, os, subprocess, sys, tarfile, tempfile
from pathlib import Path


def run(*a, **kw):
    subprocess.run(a, check=True, **kw)


def last_line(raw):
    """The last non-empty line of a tool's raw output, for an error message.
    gpgv prints each key's user ID as raw bytes, which need not be UTF-8 (a
    Latin-1 name, say), so decoding is never strict."""
    lines = raw.decode("utf-8", "backslashreplace").strip().splitlines()
    return lines[-1] if lines else "?"


def check_sig(args, sig, p):
    """Run gpgv (args) over one package and its signature: (rc, last line).
    The output is captured as bytes, never decoded as text."""
    r = subprocess.run(args + [sig, p], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    return r.returncode, last_line(r.stderr)


def verify(keyring_pkgs, pkgs):
    with tempfile.TemporaryDirectory() as tmp:
        keyrings = []
        for kp in keyring_pkgs:
            out = Path(tmp) / Path(kp).name
            out.mkdir()
            run("bsdtar", "-xf", kp, "-C", str(out), "usr/share/pacman/keyrings")
            keyrings += sorted(out.glob("usr/share/pacman/keyrings/*.gpg"))
        if not keyrings:
            raise SystemExit("no keyring found in " + " ".join(keyring_pkgs))
        # The keyrings ship ASCII-armoured: import them into a keybox of a
        # throwaway home and verify against that.
        home = Path(tmp) / "gnupg"
        home.mkdir(mode=0o700)
        try:
            for k in keyrings:
                run("gpg", "--homedir", str(home), "--batch", "--quiet", "--import", str(k),
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            args = ["gpgv", "--homedir", str(home), "--keyring", str(home / "pubring.kbx")]
            bad = []
            for p in pkgs:
                sig = p + ".sig"
                if not os.path.exists(sig):
                    bad.append(p + ": no signature")
                    continue
                rc, line = check_sig(args, sig, p)
                if rc != 0:
                    bad.append(p + ": " + line)
        finally:
            # gpg --import can start a gpg-agent (and scdaemon) for the
            # throwaway home; deleting the home does not stop it.
            subprocess.run(["gpgconf", "--homedir", str(home), "--kill", "all"],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        print(f"verified {len(pkgs) - len(bad)} of {len(pkgs)} packages against "
              f"{len(keyrings)} keyrings")
        if bad:
            for b in bad:
                print("BAD " + b, file=sys.stderr)
            raise SystemExit(1)


def build(repo, d, out, epoch):
    epoch = int(epoch)
    env = dict(os.environ, SOURCE_DATE_EPOCH=str(epoch), LC_ALL="C", TZ="UTC")
    pkgs = sorted(str(p) for p in Path(d).iterdir()
                  if p.name.endswith((".pkg.tar.zst", ".pkg.tar.xz"))) if Path(d).is_dir() else []
    members = []
    if not pkgs:
        # A repository the installed pacman names but from which the pinned set
        # installs nothing (multilib on Omarchy 4.5.0-3) still needs a database:
        # pacman -Sy reads every configured repository. It is the empty one.
        write_db(repo, members, out, epoch, 0)
        return
    with tempfile.TemporaryDirectory() as tmp:
        raw = Path(tmp) / f"{repo}.db.tar.gz"
        # --include-sigs: each entry carries its package's %PGPSIG%, as the
        # databases Omarchy and Arch serve do (repo-add omits it by default
        # since pacman 6.1).
        run("repo-add", "--quiet", "--nocolor", "--include-sigs", str(raw), *pkgs, env=env,
            stdout=subprocess.DEVNULL)
        with tarfile.open(raw, "r:*") as t:
            for m in t.getmembers():
                data = t.extractfile(m).read() if m.isfile() else None
                members.append((m.name.lstrip("./"), m, data))
    write_db(repo, members, out, epoch, len(pkgs))


def write_db(repo, members, out, epoch, npkgs):
    members.sort(key=lambda x: x[0])
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as t:
        for name, m, data in members:
            if not name:
                continue
            ti = tarfile.TarInfo(name)
            ti.type = m.type
            ti.mode = 0o755 if m.isdir() else 0o644
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = ""
            ti.mtime = epoch
            if data is not None:
                ti.size = len(data)
                t.addfile(ti, io.BytesIO(data))
            else:
                t.addfile(ti)
    z = subprocess.run(["zstd", "-q", "-19", "-T1", "--no-progress", "-c"],
                       input=buf.getvalue(), capture_output=True, check=True)
    Path(out).write_bytes(z.stdout)
    print(f"{repo}: {npkgs} packages, {len(members)} entries -> {out}")


def selftest():
    """An empty repository gives a valid, empty, deterministic database (the
    multilib case), and a missing package directory counts as empty. A
    signature check whose output is not UTF-8 (a Latin-1 user ID) is judged by
    its exit code alone, with the bytes kept in the message."""
    fake = [sys.executable, "-I", "-c",
            "import sys; sys.stderr.buffer.write(b'gpgv: Good signature from \"Jos\\xf3\"\\n');"
            " sys.exit(1 if sys.argv[2] == 'bad' else 0)"]
    if check_sig(fake, "p.sig", "good") != (0, 'gpgv: Good signature from "Jos\\xf3"'):
        raise SystemExit("selftest: a non-UTF-8 gpgv line broke a good check")
    if check_sig(fake, "p.sig", "bad") != (1, 'gpgv: Good signature from "Jos\\xf3"'):
        raise SystemExit("selftest: a non-UTF-8 gpgv line hid a failed check")
    with tempfile.TemporaryDirectory() as tmp:
        empty = Path(tmp) / "empty"
        empty.mkdir()
        a, b, c = (Path(tmp) / n for n in ("a.db", "b.db", "c.db"))
        build("multilib", str(empty), str(a), "1794614703")
        build("multilib", str(empty), str(b), "1794614703")
        build("multilib", str(Path(tmp) / "absent"), str(c), "1794614703")
        if a.read_bytes() != b.read_bytes() or a.read_bytes() != c.read_bytes():
            raise SystemExit("selftest: the empty database is not deterministic")
        raw = subprocess.run(["zstd", "-dc", str(a)], capture_output=True, check=True).stdout
        with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as t:
            if t.getmembers():
                raise SystemExit("selftest: the empty database has members")
    print("selftest: ok (an empty repository's database is valid, empty and deterministic;"
          " non-UTF-8 gpgv output is handled)")


if __name__ == "__main__":
    a = sys.argv[1:]
    if a and a[0] == "verify" and "--" in a:
        i = a.index("--")
        verify(a[1:i], a[i + 1:])
    elif a and a[0] == "build" and len(a) == 5:
        build(*a[1:])
    elif a == ["selftest"]:
        selftest()
    else:
        print(__doc__)
        sys.exit(2)
