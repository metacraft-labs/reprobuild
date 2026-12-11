## A declared executable is accepted only at a safe prefix-relative path, and
## only when something can run it -- or when its declaration names a payload
## nothing spawns (`declared_executable.DataDeclarationExtensions`).
##
## `probeDeclaredExecutable` is the one accept rule behind every realizer's
## "does this prefix carry what the package declared" question, so each rule
## is asserted against real files in a temporary prefix:
##
##   * an empty, absolute or `..`-escaping declaration is unsafe, whatever is
##     on disk;
##   * a file with any execute bit (user, group or other) is executable;
##   * a data declaration is matched case-insensitively and with a version
##     suffix (`libfoo.so.1`), and is still required to exist.
##
## No mocks: the files are written and their permissions set by the test.

import std/[os, tempfiles, unittest]

import repro_tool_profiles

proc writeFileWith(path: string; permissions: set[FilePermission]) =
  createDir(parentDir(path))
  writeFile(path, "payload")
  setFilePermissions(path, permissions)

suite "declared executable paths":

  test "an empty, absolute or escaping declaration is unsafe":
    # Mutations: accepting an absolute path, or a `..` component.
    let prefix = createTempDir("repro-declared-unsafe-", "")
    defer: removeDir(prefix)
    writeFileWith(prefix / "bin" / "tool",
      {fpUserRead, fpUserWrite, fpUserExec})
    check unsafeRelativePath("")
    check unsafeRelativePath("/bin/sh")
    check unsafeRelativePath("\\bin\\sh")
    check unsafeRelativePath("bin/../../outside")
    check unsafeRelativePath("..\\outside")
    check not unsafeRelativePath("bin/tool")
    check not unsafeRelativePath("bin/..tool")
    check probeDeclaredExecutable(prefix, "/bin/sh").verdict == deUnsafePath
    check probeDeclaredExecutable(prefix, "bin/../bin/tool").verdict ==
      deUnsafePath
    check probeDeclaredExecutable(prefix, "bin/tool").verdict == deOk

  test "any execute bit makes a file executable; none makes it refused":
    # Mutation: honouring only the owner's execute bit.
    let prefix = createTempDir("repro-declared-modes-", "")
    defer: removeDir(prefix)
    writeFileWith(prefix / "bin" / "group",
      {fpUserRead, fpUserWrite, fpGroupRead, fpGroupExec})
    writeFileWith(prefix / "bin" / "others",
      {fpUserRead, fpUserWrite, fpOthersRead, fpOthersExec})
    writeFileWith(prefix / "bin" / "plain", {fpUserRead, fpUserWrite})
    check probeDeclaredExecutable(prefix, "bin/group").verdict == deOk
    check probeDeclaredExecutable(prefix, "bin/others").verdict == deOk
    let plain = probeDeclaredExecutable(prefix, "bin/plain")
    check plain.verdict == deNotExecutable
    check plain.resolvedPath == ""
    check executableInStorePath(prefix, "bin/group") ==
      absolutePath(prefix / "bin" / "group")

  test "a data declaration needs no execute bit, in any case and with a " &
      "version suffix, but must exist":
    # Mutations: a case-sensitive extension match, not reading `.so.1` as a
    # shared library, or accepting a data declaration that is not there.
    let prefix = createTempDir("repro-declared-data-", "")
    defer: removeDir(prefix)
    writeFileWith(prefix / "lib" / "libfoo.so.1", {fpUserRead, fpUserWrite})
    writeFileWith(prefix / "share" / "MODEL.ONNX", {fpUserRead, fpUserWrite})
    check isDataDeclaration("lib/libfoo.so.1")
    check isDataDeclaration("share/MODEL.ONNX")
    check not isDataDeclaration("bin/tool")
    check probeDeclaredExecutable(prefix, "lib/libfoo.so.1").verdict == deOk
    check probeDeclaredExecutable(prefix, "share/MODEL.ONNX").verdict == deOk
    let absent = probeDeclaredExecutable(prefix, "lib/libbar.so")
    check absent.verdict == deMissing
    check absent.resolvedPath == ""
