## Whether a file is a kernel or an initramfs that GRUB can start.
##
## Only the head of the file is read. That tells a kernel from a
## placeholder, not a good kernel from a damaged one. What is not
## recognised is reported, and so is a file that cannot be read: a menu
## made of such files must not replace one that boots.

import std/strutils

from repro_core/paths import extendedPath

const
  InitramfsMagics = [
    # cpio, "newc" without and with checksums:
    # https://docs.kernel.org/driver-api/early-userspace/buffer-format.html
    "070701", "070702",
    # What Linux unpacks (`compressed_formats` in its lib/decompress.c):
    # gzip (two), bzip2, lzma, xz, lzo, lz4, zstd.
    "\x1F\x8B", "\x1F\x9E", "BZ", "\x5D\x00", "\xFD\x37", "\x89\x4C",
    "\x02\x21", "\x28\xB5"]

proc fileHead(path: string; size: int): string =
  ## The first ``size`` bytes, or all of a shorter file.
  var file = open(extendedPath(path))
  defer: file.close()
  result = newString(size)
  result.setLen(file.readBuffer(addr result[0], size))

proc kernelProblem*(path: string): string =
  ## Why GRUB could not start ``path`` as a Linux kernel; ``""`` if
  ## nothing speaks against it.
  let head = try: fileHead(path, 0x206)
             except IOError, OSError: return "cannot be read"
  # The header is that of any x86 kernel, 32-bit ones included.
  # https://docs.kernel.org/arch/x86/boot.html#the-real-mode-kernel-header
  let x86 = head.continuesWith("\x55\xAA", 0x1FE) and
            head.continuesWith("HdrS", 0x202)
  # The plain image only: one that is compressed (gzip, EFI zboot) is
  # refused, because GRUB may not be able to start it.
  # https://docs.kernel.org/arch/arm64/booting.html
  let arm64 = head.continuesWith("ARM\x64", 0x38)
  if x86 or arm64: ""
  else: "is not a Linux kernel for x86_64 or arm64"

proc initramfsProblem*(path: string): string =
  ## The same for an initramfs.
  let head = try: fileHead(path, 6)
             except IOError, OSError: return "cannot be read"
  for magic in InitramfsMagics:
    if head.startsWith(magic): return ""
  "is not an initramfs"
