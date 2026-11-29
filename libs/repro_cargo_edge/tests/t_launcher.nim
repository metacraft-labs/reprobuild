## The launcher of a fed compile edge (`repro_cargo_edge/launcher`): token
## expansion, slot filling in printed order, empty kinds, path-list slots,
## the `rustc-env` variables, and the launch record with the unit's
## `env-dep` names.
##
## The directive records are written with the production codec
## (`directive_record`), as a run edge writes them; they are the launcher's
## real input, not a stand-in for one. The last cases run the real rustc
## through `runLaunch` and read the dep-info file it writes, so the
## `# env-dep:` format is checked against the suite's rustc. NO MOCKS.
##
## Falsifying mutation (applied, observed to fail, reverted; see the
## change's report): filling a slot's values in reverse order fails "the
## slots are filled in printed order".

import std/[algorithm, os, osproc, sequtils, strutils, tempfiles, unittest]

import repro_cargo_edge/[cargo_plan, directive_record, launcher, record_mode]

const Run = "bdep-0.1.0-00000000000000aa"
const Other = "sysdep-0.1.0-00000000000000bb"

proc feeder(work, run: string): LaunchFeeder =
  result = LaunchFeeder(run: run, directives: work / run / "directives",
    outDir: work / run / "out")
  createDir(result.directives)
  createDir(result.outDir)

proc put(f: LaunchFeeder; kind: string; values: seq[string]) =
  writeDirectiveRecord(f.directives / directiveFileName(kind),
    DirectiveRecord(run: f.run, kind: kind, values: values))

proc putAllEmpty(f: LaunchFeeder) =
  for kind in DirectiveKinds: f.put(kind, @[])

proc slot(kind, run: string; bin = ""): string =
  slotToken(PlanSlot(kind: kind, run: run, bin: bin))

proc opts(feeders: seq[LaunchFeeder]; command: seq[string];
          roots: seq[string] = @[]; envSlots: seq[string] = @[]):
    LaunchOptions =
  LaunchOptions(record: "/r/launch.rbsz", depInfo: "/r/u.d",
    feeders: feeders, envSlots: envSlots, roots: roots,
    command: @["/bin/rustc"] & command)

suite "the launcher":

  test "the arguments round-trip through launcherArgv":
    let f = LaunchFeeder(run: Run, directives: "/o/d", outDir: "/o/out")
    let roots = parseRecordRoots("project=/p\nout=/o")
    let argv = launcherArgv("/bin/launcher", "/u/rec", "/u/u.d", [f], [Run],
      roots, ["/bin/rustc", "--crate-name", "x"])
    let o = parseLaunchArgs(argv[1 .. ^1])
    check o.record == "/u/rec"
    check o.depInfo == "/u/u.d"
    check o.feeders == @[f]
    check o.envSlots == @[Run]
    check o.roots == @["project=/p", "out=/o"]
    check o.command == @["/bin/rustc", "--crate-name", "x"]
    for bad in [@["--dep-info", "/d", "--", "/bin/rustc"],
                @["--record", "/r", "--", "/bin/rustc"],
                @["--record", "/r", "--dep-info", "/d", "--", "rustc"],
                @["--record", "/r", "--dep-info", "/d", "--env-slot", Run,
                  "--", "/bin/rustc"],
                @["--record", "/r", "--dep-info", "/d"]]:
      expect LauncherError:
        discard parseLaunchArgs(bad)

  test "tokens are expanded: OUT_DIR as the feeder's, roots, and $$":
    let work = createTempDir("launcher-tokens-", "")
    defer: removeDir(work)
    let f = feeder(work, Run)
    f.putAllEmpty()
    f.put("rustc-link-search-in-out-dir", @["native=${OUT_DIR}/lib"])
    f.put("rustc-cfg", @["v=\"a$$b\"", "${project}/src"])
    let l = completeLaunch(opts(@[f], @[slot("rustc-cfg", Run),
      slot("rustc-link-search-in-out-dir", Run)], @["project=/p"]), [])
    check l.argv == @["/bin/rustc", "--cfg", "v=\"a$b\"", "--cfg", "/p/src",
      "-L", "native=" & f.outDir & "/lib"]
    # A token naming a root the launcher was not given fails the launch.
    f.put("rustc-cfg", @["${store}/x"])
    expect LauncherError:
      discard completeLaunch(opts(@[f], @[slot("rustc-cfg", Run)],
        @["project=/p"]), [])

  test "the slots are filled in printed order, each as cargo's flags":
    let work = createTempDir("launcher-order-", "")
    defer: removeDir(work)
    let f = feeder(work, Run)
    f.putAllEmpty()
    f.put("rustc-cfg", @["zeta", "alpha", "mid"])
    f.put("rustc-check-cfg", @["cfg(zeta)", "cfg(alpha)"])
    f.put("rustc-link-lib", @["static=z", "a"])
    f.put("rustc-link-search-in-out-dir",
      @["${OUT_DIR}/b", "native=${OUT_DIR}/a", "${OUT_DIR}/b"])
    f.put("rustc-link-search-outside-out-dir", @["/z", "all=/a"])
    f.put("rustc-link-arg", @["-Wl,-z", "-Wl,-a"])
    f.put("rustc-link-arg-bin", @["tool=-Wl,tool", "app=-Wl,app2",
      "app=-Wl,app1"])
    let o = f.outDir
    let l = completeLaunch(opts(@[f], @["--crate-name", "x",
      slot("rustc-cfg", Run), slot("rustc-check-cfg", Run),
      slot("rustc-link-search-in-out-dir", Run),
      slot("rustc-link-search-outside-out-dir", Run),
      slot("rustc-link-lib", Run), slot("rustc-link-arg", Run),
      slot("rustc-link-arg-bin", Run, "app"), "--edition=2021"]), [])
    check l.argv == @["/bin/rustc", "--crate-name", "x",
      "--cfg", "zeta", "--cfg", "alpha", "--cfg", "mid",
      "--check-cfg", "cfg(zeta)", "--check-cfg", "cfg(alpha)",
      "-L", o & "/b", "-L", "native=" & o & "/a", "-L", o & "/b",
      "-L", "/z", "-L", "all=/a",
      "-l", "static=z", "-l", "a",
      "-C", "link-arg=-Wl,-z", "-C", "link-arg=-Wl,-a",
      "-C", "link-arg=-Wl,app2", "-C", "link-arg=-Wl,app1",
      "--edition=2021"]
    check l.env.len == 0

  test "an empty kind leaves nothing behind":
    let work = createTempDir("launcher-empty-", "")
    defer: removeDir(work)
    let f = feeder(work, Run)
    f.putAllEmpty()
    f.put("rustc-cfg", @["only"])
    var command = @["--a"]
    for kind in SlotDirectiveKinds:
      if kind == "rustc-env": continue
      command.add slot(kind, Run, if kind == "rustc-link-arg-bin": "app"
                                  else: "")
    command.add "--b"
    let l = completeLaunch(opts(@[f], command), [])
    check l.argv == @["/bin/rustc", "--a", "--cfg", "only", "--b"]

  test "two feeders, each read from its own records":
    let work = createTempDir("launcher-two-", "")
    defer: removeDir(work)
    let a = feeder(work, Run)
    let b = feeder(work, Other)
    a.putAllEmpty()
    b.putAllEmpty()
    a.put("rustc-link-search-in-out-dir", @["${OUT_DIR}/la"])
    b.put("rustc-link-search-in-out-dir", @["${OUT_DIR}/lb"])
    let l = completeLaunch(opts(@[a, b], @[
      slot("rustc-link-search-in-out-dir", Other),
      slot("rustc-link-search-in-out-dir", Run)]), [])
    check l.argv == @["/bin/rustc", "-L", b.outDir & "/lb", "-L",
      a.outDir & "/la"]
    # A record of another run, under this run's name, is refused.
    copyFile(b.directives / directiveFileName("rustc-cfg"),
      a.directives / directiveFileName("rustc-cfg"))
    expect LauncherError:
      discard completeLaunch(opts(@[a, b], @[slot("rustc-cfg", Run)]), [])
    # So is a slot naming no feeder.
    expect LauncherError:
      discard completeLaunch(opts(@[b], @[slot("rustc-link-lib", Run)]), [])

  test "a path list's slot entries become paths; rustc-env is set in order":
    let work = createTempDir("launcher-env-", "")
    defer: removeDir(work)
    let f = feeder(work, Run)
    f.putAllEmpty()
    f.put("rustc-link-search-in-out-dir",
      @["native=${OUT_DIR}/n", "${OUT_DIR}/m"])
    f.put("rustc-env", @["GEN=${OUT_DIR}/gen.rs", "X=1", "X=2=3"])
    let env = @[("LD_LIBRARY_PATH", "/first:" &
      slot("rustc-link-search-in-out-dir", Run) & ":/last"),
      ("OTHER", "untouched")]
    let l = completeLaunch(opts(@[f], @[], envSlots = @[Run]), env)
    check l.env == @[
      ("LD_LIBRARY_PATH", "/first:" & f.outDir & "/n:" & f.outDir &
        "/m:/last"),
      ("GEN", f.outDir & "/gen.rs"), ("X", "1"), ("X", "2=3")]
    let rec = launchRecordOf(l, @["out=" & work], "")
    check rec.env == @["GEN=${out}/" & Run & "/out/gen.rs",
      "LD_LIBRARY_PATH=/first:${out}/" & Run & "/out/n:${out}/" & Run &
      "/out/m:/last", "X=2=3"]
    # Only a link-search kind may stand in a path list.
    expect LauncherError:
      discard completeLaunch(opts(@[f], @[]),
        @[("PATH", slot("rustc-cfg", Run))])

  test "env-dep names are read from dep-info lines":
    check envDepNames("x.rlib: src/lib.rs\n\nsrc/lib.rs:\n\n" &
      "# env-dep:CARGO_PKG_NAME=x\n# env-dep:UNSET\n" &
      "# env-dep:B=a=b\n# env-dep:UNSET\n") ==
      @["B", "CARGO_PKG_NAME", "UNSET"]
    check envDepNames("x.rlib: src/lib.rs\n").len == 0

  test "runLaunch runs the real rustc, waits, and records the executed " &
      "argv and the env-dep names":
    let rustc = findExe("rustc")
    require rustc.len > 0
    let work = createTempDir("launcher-run-", "")
    defer: removeDir(work)
    let src = work / "src"
    createDir(src)
    writeFile(src / "lib.rs",
      "pub const A: &str = env!(\"CG5_FROM_SCRIPT\");\n" &
      "pub const B: Option<&str> = option_env!(\"CG5_NEVER_SET\");\n" &
      "#[cfg(built)] pub fn built() {}\n")
    let f = feeder(work / "out", Run)
    f.putAllEmpty()
    f.put("rustc-cfg", @["built"])
    f.put("rustc-env", @["CG5_FROM_SCRIPT=${OUT_DIR}/x"])
    let unitDir = work / "out" / "unit"
    createDir(unitDir)
    let o = LaunchOptions(record: unitDir / LaunchRecordFileName,
      depInfo: unitDir / "cg5x.d", feeders: @[f], envSlots: @[Run],
      roots: @["project=" & work, "out=" & work / "out"],
      command: @[rustc, "--crate-name", "cg5x", "--edition=2021",
        "--crate-type", "lib", "--emit=dep-info,metadata,link",
        slot("rustc-cfg", Run), "--out-dir", unitDir, src / "lib.rs"])
    check runLaunch(o) == 0
    check fileExists(unitDir / "libcg5x.rlib")
    let rec = readLaunchRecord(o.record)
    check rec.envDeps == @["CG5_FROM_SCRIPT", "CG5_NEVER_SET"]
    # rustc is under no root given here, so it stays as it is.
    check rec.argv == @[rustc,
      "--crate-name", "cg5x", "--edition=2021", "--crate-type", "lib",
      "--emit=dep-info,metadata,link", "--cfg", "built",
      "--out-dir", "${out}/unit", "${project}/src/lib.rs"]
    check rec.env == @["CG5_FROM_SCRIPT=${out}/" & Run & "/out/x"]
    # No physical path of the roots is left in the record.
    let bytes = readFile(o.record)
    check work notin bytes

  test "a failed compile ends with rustc's status and writes no record":
    let rustc = findExe("rustc")
    require rustc.len > 0
    let work = createTempDir("launcher-fail-", "")
    defer: removeDir(work)
    writeFile(work / "bad.rs", "this is not rust\n")
    let f = feeder(work / "out", Run)
    f.putAllEmpty()
    let o = LaunchOptions(record: work / LaunchRecordFileName,
      depInfo: work / "bad.d", feeders: @[f],
      roots: @["project=" & work],
      command: @[rustc, "--crate-name", "bad", "--crate-type", "lib",
        "--emit=dep-info,metadata", "--out-dir", work, work / "bad.rs"])
    check runLaunch(o) != 0
    check not fileExists(o.record)
