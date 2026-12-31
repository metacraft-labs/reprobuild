Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Invoke-WithRetry {
  # The cache-less windows-diy toolchain pulls every tool from a public CDN
  # (conda-forge for clingo, WinLibs for gcc, ...), and those flake: a single
  # `no healthy upstream` (proxy 503) fetching clingo has failed the whole ~2h
  # Windows release leg. 4 attempts over ~12s was not enough to ride out a
  # sustained CDN blip, so retry longer -- 6 attempts with capped linear
  # backoff (3,6,9,12,15s -> ~45s total) survives a minute-long outage while
  # still failing fast on a genuine, persistent error.
  param(
    [Parameter(Mandatory = $true)]
    [scriptblock]$Script,
    [int]$Attempts = 6,
    [int]$DelaySeconds = 3
  )

  for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
    try {
      return & $Script
    } catch {
      if ($attempt -ge $Attempts) {
        throw
      }
      $wait = [Math]::Min($DelaySeconds * $attempt, 30)
      Write-Host ("  download attempt {0}/{1} failed ({2}); retrying in {3}s..." -f `
        $attempt, $Attempts, $_.Exception.Message, $wait)
      Start-Sleep -Seconds $wait
    }
  }
}

function Get-WindowsArch {
  $overrideRaw = [Environment]::GetEnvironmentVariable("WINDOWS_DIY_ARCH_OVERRIDE")
  if (-not [string]::IsNullOrWhiteSpace($overrideRaw)) {
    $override = $overrideRaw.Trim().ToLowerInvariant()
    switch ($override) {
      "x64" {
        Write-Warning "WINDOWS_DIY_ARCH_OVERRIDE=x64 is forcing architecture detection."
        return "x64"
      }
      "arm64" {
        Write-Warning "WINDOWS_DIY_ARCH_OVERRIDE=arm64 is forcing architecture detection."
        return "arm64"
      }
      default {
        throw "Unsupported WINDOWS_DIY_ARCH_OVERRIDE value '$overrideRaw'. Supported values: x64, arm64."
      }
    }
  }

  $systemType = (Get-CimInstance Win32_ComputerSystem).SystemType.ToLowerInvariant()
  if ($systemType.Contains("arm64")) { return "arm64" }
  if ($systemType.Contains("x64") -or $systemType.Contains("x86_64")) { return "x64" }
  throw "Unsupported Windows architecture '$systemType'."
}

function Get-PeMachine {
  ## The COFF Machine field of a PE image, as the 16-bit value the PE/COFF
  ## specification defines (https://learn.microsoft.com/windows/win32/debug/pe-format#machine-types):
  ## 0x8664 for x64, 0xAA64 for ARM64, 0x014C for x86. Throws on a file that
  ## is not a PE image, so a truncated download cannot pass for a machine.
  param([Parameter(Mandatory = $true)][string]$Path)

  $full = (Resolve-Path -LiteralPath $Path).ProviderPath
  $stream = [IO.File]::OpenRead($full)
  $reader = New-Object IO.BinaryReader($stream)
  try {
    if ($stream.Length -lt 0x40 -or $reader.ReadUInt16() -ne 0x5a4d) {
      throw "Not a PE image (no MZ header): $full"
    }
    $stream.Position = 0x3c
    $peOffset = $reader.ReadUInt32()
    if ($peOffset + 6 -gt $stream.Length) { throw "Not a PE image (truncated): $full" }
    $stream.Position = $peOffset
    if ($reader.ReadUInt32() -ne 0x4550) { throw "Not a PE image (no PE signature): $full" }
    return [int]$reader.ReadUInt16()
  } finally {
    $reader.Dispose()
    $stream.Dispose()
  }
}

function Get-WindowsArchPeMachine {
  ## The PE machine a native image for $Arch carries.
  param([Parameter(Mandatory = $true)][string]$Arch)
  switch ($Arch) {
    "x64" { return 0x8664 }
    "arm64" { return 0xAA64 }
    default { throw "unsupported Windows architecture '$Arch' (expected x64 or arm64)." }
  }
}

function Assert-PeMachine {
  ## Refuse an image that is not native to $Arch -- the check that keeps an x64
  ## DLL or compiler from passing for an arm64 one under emulation.
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Arch,
    [Parameter(Mandatory = $true)][string]$Consumer
  )
  $expected = Get-WindowsArchPeMachine -Arch $Arch
  $actual = Get-PeMachine -Path $Path
  if ($actual -ne $expected) {
    throw ("{0}: {1} is a PE image for machine 0x{2:X4}, not the {3} machine 0x{4:X4}." -f
      $Consumer, $Path, $actual, $Arch, $expected)
  }
}

function Read-PeImportDirectoryNames {
  ## The DLL names one of a PE image's import directories names, in table
  ## order. $Directory is the data-directory index: 1 for the import table,
  ## 13 for the delay-load import table. PE/COFF layout:
  ## https://learn.microsoft.com/windows/win32/debug/pe-format ("Optional
  ## Header Data Directories", "The .idata Section", "Delay-Load Import
  ## Tables"). An import descriptor is 20 bytes with the name RVA at +12; a
  ## delay-load descriptor is 32 bytes with its attributes at +0 and the name
  ## at +4. Each table ends at an all-zero descriptor, here its zero name.
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][ValidateSet(1, 13)][int]$Directory
  )

  $bytes = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).ProviderPath)
  $pe = [BitConverter]::ToInt32($bytes, 0x3c)
  if ($pe -lt 0 -or $pe + 24 -gt $bytes.Length -or [BitConverter]::ToUInt32($bytes, $pe) -ne 0x4550) {
    throw "Not a PE image: $Path"
  }
  $sections = [BitConverter]::ToUInt16($bytes, $pe + 6)
  $optSize = [BitConverter]::ToUInt16($bytes, $pe + 20)
  $opt = $pe + 24
  $pe32Plus = [BitConverter]::ToUInt16($bytes, $opt) -eq 0x20b
  $imageBase = if ($pe32Plus) { [BitConverter]::ToUInt64($bytes, $opt + 24) } else { [uint64][BitConverter]::ToUInt32($bytes, $opt + 28) }
  $dirCount = [BitConverter]::ToUInt32($bytes, $opt + $(if ($pe32Plus) { 108 } else { 92 }))
  if ($Directory -ge $dirCount) { return @() }
  $dataDirs = $opt + $(if ($pe32Plus) { 112 } else { 96 })
  $tableRva = [BitConverter]::ToUInt32($bytes, $dataDirs + 8 * $Directory)
  if ($tableRva -eq 0) { return @() }
  $sectionTable = $opt + $optSize
  $toOffset = {
    param([uint64]$rva)
    for ($i = 0; $i -lt $sections; $i++) {
      $h = $sectionTable + $i * 40
      $virtSize = [BitConverter]::ToUInt32($bytes, $h + 8)
      $va = [BitConverter]::ToUInt32($bytes, $h + 12)
      $rawSize = [BitConverter]::ToUInt32($bytes, $h + 16)
      $raw = [BitConverter]::ToUInt32($bytes, $h + 20)
      $span = [Math]::Max($virtSize, $rawSize)
      if ($rva -ge $va -and $rva -lt $va + $span) { return [int]($rva - $va + $raw) }
    }
    return -1
  }
  $stride = if ($Directory -eq 13) { 32 } else { 20 }
  $nameField = if ($Directory -eq 13) { 4 } else { 12 }
  $names = New-Object System.Collections.Generic.List[string]
  $entry = & $toOffset $tableRva
  if ($entry -lt 0) { throw "Import directory $Directory outside every section: $Path" }
  while ($entry + $stride -le $bytes.Length) {
    $nameRef = [uint64][BitConverter]::ToUInt32($bytes, $entry + $nameField)
    if ($nameRef -eq 0) { break }
    # A delay-load descriptor whose attributes lack bit 0 is the old form,
    # whose fields are virtual addresses rather than RVAs.
    if ($Directory -eq 13 -and ([BitConverter]::ToUInt32($bytes, $entry) -band 1) -eq 0) {
      if ($nameRef -lt $imageBase) { throw "Delay-load name below the image base: $Path" }
      $nameRef -= $imageBase
    }
    $at = & $toOffset $nameRef
    if ($at -lt 0) { throw "Import name outside every section: $Path" }
    $end = [Array]::IndexOf($bytes, [byte]0, $at)
    if ($end -lt 0) { throw "Unterminated import name: $Path" }
    $names.Add([Text.Encoding]::ASCII.GetString($bytes, $at, $end - $at))
    $entry += $stride
  }
  # Not `,$names`: a wrapped array would iterate as ONE element in a caller's
  # foreach, and the closure audit would check nothing.
  return $names.ToArray()
}

function Get-PeImportNames {
  ## The DLL names in a PE image's import table (data directory 1).
  param([Parameter(Mandatory = $true)][string]$Path)
  return Read-PeImportDirectoryNames -Path $Path -Directory 1
}

function Get-PeDelayImportNames {
  ## The DLL names in a PE image's delay-load import table (data directory
  ## 13). The loader resolves these on first call instead of at start-up, so
  ## a missing one passes a launch smoke test and fails later, in the field.
  param([Parameter(Mandatory = $true)][string]$Path)
  return Read-PeImportDirectoryNames -Path $Path -Directory 13
}

function Get-WindowsReleaseOsDlls {
  ## The Windows DLLs a release archive may rely on, from
  ## windows/release-os-dlls.txt: a case-insensitive map of DLL name to the
  ## reason the release needs it. Lines are "<name> <reason>"; # starts a
  ## comment. A line without a reason, or a name that is not a DLL, is refused.
  param([string]$Path = "")
  if ([string]::IsNullOrEmpty($Path)) { $Path = Join-Path $PSScriptRoot "release-os-dlls.txt" }
  $map = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($raw in (Get-Content -LiteralPath $Path)) {
    $line = $raw.Trim()
    if ($line -eq "" -or $line.StartsWith("#")) { continue }
    $parts = $line -split '\s+', 2
    if ($parts[0] -notmatch '^[A-Za-z0-9_]+\.dll$') { throw "${Path}: '$($parts[0])' is not a DLL name" }
    if ($parts.Count -lt 2 -or [string]::IsNullOrWhiteSpace($parts[1])) { throw "${Path}: $($parts[0]) has no reason" }
    if ($map.ContainsKey($parts[0])) { throw "${Path}: $($parts[0]) is listed twice" }
    $map[$parts[0]] = $parts[1].Trim()
  }
  return $map
}

function Test-PeImageHeader {
  ## True when the file starts with the DOS "MZ" signature, the mark of a PE
  ## image candidate. Whether it is a readable PE image is the caller's check.
  param([Parameter(Mandatory = $true)][string]$Path)
  $stream = [IO.File]::OpenRead($Path)
  try {
    if ($stream.Length -lt 2) { return $false }
    return ($stream.ReadByte() -eq 0x4d -and $stream.ReadByte() -eq 0x5a)
  } finally { $stream.Dispose() }
}

function Get-WindowsClosureViolations {
  ## The shared rule of the release closure audit, over $Images (FileInfo
  ## objects; $Root names them in messages, relative and with "/"):
  ##   - every image is a PE image of the leg's machine ($Arch);
  ##   - every DLL an image imports or delay-loads is an API set
  ##     (api-ms-win-*, ext-ms-win-*), a file in $BinDir of the leg's machine,
  ##     or an operating-system DLL: named in windows/release-os-dlls.txt (or
  ##     $OsDlls) AND present in $SystemDir. Presence in System32 alone does
  ##     not qualify a DLL, because System32 also holds redistributables (the
  ##     Visual C++ runtime) that a clean machine lacks.
  ## Names match without regard to case, as the Windows loader matches them,
  ## on any host. Returns @{ Violations; SystemUsed }.
  param(
    [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Images,
    [Parameter(Mandatory = $true)][string]$Root,
    [Parameter(Mandatory = $true)][string]$BinDir,
    [Parameter(Mandatory = $true)][string]$Arch,
    [string]$SystemDir = "",
    [string[]]$OsDlls = $null
  )
  $osDllNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  if ($null -eq $OsDlls) { $OsDlls = @((Get-WindowsReleaseOsDlls).Keys) }
  foreach ($n in $OsDlls) { [void]$osDllNames.Add($n) }
  if ([string]::IsNullOrEmpty($SystemDir)) {
    if ([string]::IsNullOrEmpty($env:SystemRoot)) { throw "closure audit: no -SystemDir and no SystemRoot to find System32 in." }
    $SystemDir = Join-Path $env:SystemRoot "System32"
  }
  if (-not (Test-Path -LiteralPath $SystemDir -PathType Container)) { throw "closure audit: the system directory $SystemDir does not exist" }
  $systemNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($f in @(Get-ChildItem -LiteralPath $SystemDir -File)) { [void]$systemNames.Add($f.Name) }
  # bin/'s files by name, each with its PE machine (or $null: not readable).
  $binMachines = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
  if (Test-Path -LiteralPath $BinDir -PathType Container) {
    foreach ($f in @(Get-ChildItem -LiteralPath $BinDir -File)) {
      $m = $null
      try { $m = Get-PeMachine -Path $f.FullName } catch { $m = $null }
      $binMachines[$f.Name] = $m
    }
  }
  $expected = Get-WindowsArchPeMachine -Arch $Arch
  $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
  $violations = New-Object System.Collections.Generic.List[string]
  $systemUsed = New-Object 'System.Collections.Generic.SortedSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($image in $Images) {
    $full = [IO.Path]::GetFullPath($image.FullName)
    $rel = if ($full.StartsWith($rootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
      $full.Substring($rootFull.Length + 1).Replace('\', '/') } else { $image.Name }
    try {
      Assert-PeMachine -Path $image.FullName -Arch $Arch -Consumer "closure-audit"
    } catch {
      $violations.Add($_.Exception.Message)
      continue
    }
    $refs = @()
    $refs += @(Get-PeImportNames -Path $image.FullName | ForEach-Object { @{ name = $_; verb = "imports" } })
    $refs += @(Get-PeDelayImportNames -Path $image.FullName | ForEach-Object { @{ name = $_; verb = "delay-loads" } })
    foreach ($ref in $refs) {
      $import = $ref.name
      if ($import -match '^(?i)(api|ext)-ms-win-') { continue }
      if ($binMachines.ContainsKey($import)) {
        $m = $binMachines[$import]
        if ($null -ne $m -and $m -ne $expected) {
          $violations.Add(("{0} {1} {2}, which is an image for machine 0x{3:X4}, not the {4} machine 0x{5:X4}" -f
            $rel, $ref.verb, $import, $m, $Arch, $expected))
        }
        continue   # an unreadable bin/ file is reported when it is audited as an image
      }
      $inSystemDir = $systemNames.Contains($import)
      if ($inSystemDir -and $osDllNames.Contains($import)) {
        [void]$systemUsed.Add($import)
        continue
      }
      if ($inSystemDir) {
        $violations.Add("$rel $($ref.verb) $import, which the system directory holds but which is not a Windows component on windows/release-os-dlls.txt (a redistributable ships in bin/; a Windows DLL is added there with its reason)")
        continue
      }
      $violations.Add("$rel $($ref.verb) $import, which is neither in bin/ nor an operating-system DLL")
    }
  }
  return @{ Violations = $violations; SystemUsed = $systemUsed }
}

function Assert-WindowsDllClosure {
  ## The release closure audit over one bin/ directory (windows/
  ## stage-release-dlls.ps1 runs it on build\bin before packaging): every
  ## .exe and .dll in $BinDir passes Get-WindowsClosureViolations' rule.
  ## Every image in $BinDir is itself checked, so a DLL resolved from $BinDir
  ## has its own imports audited too, which makes the walk transitive. Throws
  ## listing every violation; a $BinDir with no image is refused, because an
  ## audit that checked nothing must not pass. $SystemDir defaults to the
  ## host's System32 and $OsDlls to windows/release-os-dlls.txt; tests pass
  ## stand-ins.
  param(
    [Parameter(Mandatory = $true)][string]$BinDir,
    [Parameter(Mandatory = $true)][string]$Arch,
    [string]$SystemDir = "",
    [string[]]$OsDlls = $null
  )
  $images = @(Get-ChildItem -LiteralPath $BinDir -File | Where-Object { $_.Extension -in @('.exe', '.dll') })
  if ($images.Count -eq 0) { throw "closure audit failed for ${BinDir}: no .exe or .dll image to audit" }
  $r = Get-WindowsClosureViolations -Images $images -Root $BinDir -BinDir $BinDir -Arch $Arch -SystemDir $SystemDir -OsDlls $OsDlls
  if ($r.Violations.Count -ne 0) {
    throw ("closure audit failed for $BinDir`n  " + ($r.Violations -join "`n  "))
  }
  Write-Host "closure audit: $($images.Count) image(s) in $BinDir, every import resolved"
  Write-Host "closure audit: operating-system DLLs relied on: $(@($r.SystemUsed) -join ', ')"
}

function Copy-WindowsImportClosure {
  ## Stage into $BinDir exactly the DLLs its images need and do not already
  ## have: walk the import and delay-load import tables of every .exe and .dll
  ## in $BinDir; each DLL named there that is not an API set, not in $BinDir
  ## and not an operating-system DLL (windows/release-os-dlls.txt or $OsDlls,
  ## and present in $SystemDir) is copied from the first of $SourceDirs that
  ## holds it, checked to be of the $Arch machine; repeat until nothing is
  ## missing, so a staged DLL's own imports are staged too. An import that no
  ## source holds is refused by name. This replaces a best-effort list of
  ## runtime DLLs: nothing is staged that no image imports.
  ##
  ## First, every DLL in $BinDir that one of $SourceDirs also holds, other
  ## than $KeepNames (DLLs the caller stages on purpose, such as the ones
  ## loaded by name rather than imported), is removed, so a copy left by an
  ## earlier build on a persistent runner cannot survive unless an image
  ## imports it.
  ##
  ## $ExtraImageDirs are directories of images that ship beside bin/ (the
  ## archive's lib/, from build\lib): their imports are walked too, and what
  ## they need is staged into bin/, where the archive audit requires it.
  ## Returns the names copied.
  param(
    [Parameter(Mandatory = $true)][string]$BinDir,
    [Parameter(Mandatory = $true)][string[]]$SourceDirs,
    [Parameter(Mandatory = $true)][string]$Arch,
    [string]$SystemDir = "",
    [string[]]$OsDlls = $null,
    [string[]]$KeepNames = @(),
    [string[]]$ExtraImageDirs = @()
  )
  $osDllNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  if ($null -eq $OsDlls) { $OsDlls = @((Get-WindowsReleaseOsDlls).Keys) }
  foreach ($n in $OsDlls) { [void]$osDllNames.Add($n) }
  if ([string]::IsNullOrEmpty($SystemDir)) {
    if ([string]::IsNullOrEmpty($env:SystemRoot)) { throw "import closure: no -SystemDir and no SystemRoot to find System32 in." }
    $SystemDir = Join-Path $env:SystemRoot "System32"
  }
  if (-not (Test-Path -LiteralPath $SystemDir -PathType Container)) { throw "import closure: the system directory $SystemDir does not exist" }
  $systemNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($f in @(Get-ChildItem -LiteralPath $SystemDir -File)) { [void]$systemNames.Add($f.Name) }
  $keep = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($n in $KeepNames) { [void]$keep.Add($n) }
  # Each source DLL by name; the first source to hold a name wins.
  $sources = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($dir in $SourceDirs) {
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw "import closure: source directory $dir does not exist" }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter *.dll)) {
      if (-not $sources.ContainsKey($f.Name)) { $sources[$f.Name] = $f.FullName }
    }
  }
  foreach ($f in @(Get-ChildItem -LiteralPath $BinDir -File -Filter *.dll)) {
    if ($sources.ContainsKey($f.Name) -and -not $keep.Contains($f.Name)) {
      Remove-Item -LiteralPath $f.FullName -Force
      Write-Host "  removed $($f.Name) (an earlier staging; re-staged only if an image imports it)"
    }
  }
  $copied = New-Object System.Collections.Generic.List[string]
  # bin/'s names, matched without regard to case as the loader matches them.
  $binNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  foreach ($f in @(Get-ChildItem -LiteralPath $BinDir -File)) { [void]$binNames.Add($f.Name) }
  $checked = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
  $pending = New-Object 'System.Collections.Generic.Queue[string]'
  foreach ($f in @(Get-ChildItem -LiteralPath $BinDir -File | Where-Object { $_.Extension -in @('.exe', '.dll') })) {
    $pending.Enqueue($f.FullName)
  }
  foreach ($dir in $ExtraImageDirs) {
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Recurse | Where-Object { $_.Extension -in @('.exe', '.dll') })) {
      $pending.Enqueue($f.FullName)
    }
  }
  while ($pending.Count -gt 0) {
    $image = $pending.Dequeue()
    if (-not $checked.Add($image)) { continue }
    $imageName = Split-Path -Leaf $image
    $names = @(Get-PeImportNames -Path $image) + @(Get-PeDelayImportNames -Path $image)
    foreach ($import in $names) {
      if ($import -match '^(?i)(api|ext)-ms-win-') { continue }
      if ($binNames.Contains($import)) { continue }
      if ($osDllNames.Contains($import) -and $systemNames.Contains($import)) { continue }
      if (-not $sources.ContainsKey($import)) {
        throw "import closure: $imageName imports $import, which no source holds (sources: $($SourceDirs -join ', '))"
      }
      $src = $sources[$import]
      Assert-PeMachine -Path $src -Arch $Arch -Consumer "import closure"
      # The source file's own name, not the import's spelling: an import may
      # say MSVCP140.dll for msvcp140.dll, and the shipped name stays stable.
      $name = Split-Path -Leaf $src
      $dest = Join-Path $BinDir $name
      Copy-Item -LiteralPath $src -Destination $dest -Force
      Write-Host "  staged $name  <-  $src  (imported by $imageName)"
      [void]$binNames.Add($name)
      $copied.Add($name)
      $pending.Enqueue($dest)
    }
  }
  return $copied.ToArray()
}

function Assert-WindowsArchiveClosure {
  ## The release closure audit over an extracted Windows release archive
  ## ($Root, the directory holding bin/): every PE image anywhere in it --
  ## bin/, lib/, or any other directory; a file is an image when it starts
  ## with "MZ", whatever its name -- passes Get-WindowsClosureViolations'
  ## rule, with bin/ as the one directory imports may resolve to. An image
  ## outside bin/ is loaded by a process started from bin/, so it gets no
  ## directory of its own to resolve from. A file that starts with "MZ" but
  ## is not a readable PE image is refused, and so is an archive with no
  ## image in bin/.
  param(
    [Parameter(Mandatory = $true)][string]$Root,
    [Parameter(Mandatory = $true)][string]$Arch,
    [string]$SystemDir = "",
    [string[]]$OsDlls = $null
  )
  $binDir = Join-Path $Root "bin"
  $binImages = @()
  if (Test-Path -LiteralPath $binDir -PathType Container) {
    $binImages = @(Get-ChildItem -LiteralPath $binDir -File | Where-Object { $_.Extension -in @('.exe', '.dll') })
  }
  if ($binImages.Count -eq 0) { throw "closure audit failed for ${Root}: no .exe or .dll image in bin/" }
  $images = New-Object System.Collections.Generic.List[object]
  $malformed = New-Object System.Collections.Generic.List[string]
  $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
  foreach ($f in @(Get-ChildItem -LiteralPath $Root -File -Recurse)) {
    if (-not (Test-PeImageHeader -Path $f.FullName)) { continue }
    try {
      [void](Get-PeMachine -Path $f.FullName)
      $images.Add($f)
    } catch {
      $rel = [IO.Path]::GetFullPath($f.FullName).Substring($rootFull.Length + 1).Replace('\', '/')
      $malformed.Add("$rel starts with MZ but is not a readable PE image ($($_.Exception.Message))")
    }
  }
  $r = Get-WindowsClosureViolations -Images $images.ToArray() -Root $Root -BinDir $binDir -Arch $Arch -SystemDir $SystemDir -OsDlls $OsDlls
  $all = @($malformed) + @($r.Violations)
  if ($all.Count -ne 0) {
    throw ("closure audit failed for $Root`n  " + ($all -join "`n  "))
  }
  Write-Host "closure audit: $($images.Count) image(s) in $Root, every import resolved"
  Write-Host "closure audit: operating-system DLLs relied on: $(@($r.SystemUsed) -join ', ')"
}

function Get-WindowsArchRuntimeNames {
  ## The one per-arch table of names the Windows legs differ in (reprobuild-pm
  ## Distribution-And-Packaging.md §7.1, W4): OpenSSL's DLL suffix (OpenSSL's
  ## mingw targets name their DLLs libssl-3-x64.dll / libssl-3-arm64.dll), the
  ## matching Nim `-d:sslVersion` value Nim's std/openssl loads them by, and the
  ## MSYS2 environment and package prefix the OpenSSL/zstd archives come from.
  param([Parameter(Mandatory = $true)][string]$Arch)
  switch ($Arch) {
    "x64" {
      return @{
        OpenSslDlls = @("libssl-3-x64.dll", "libcrypto-3-x64.dll")
        NimSslVersion = "3-x64"
        Msys2Env = "ucrt64"
        Msys2PackagePrefix = "mingw-w64-ucrt-x86_64"
      }
    }
    "arm64" {
      return @{
        OpenSslDlls = @("libssl-3-arm64.dll", "libcrypto-3-arm64.dll")
        NimSslVersion = "3-arm64"
        Msys2Env = "clangarm64"
        Msys2PackagePrefix = "mingw-w64-clang-aarch64"
      }
    }
    default { throw "unsupported Windows architecture '$Arch' (expected x64 or arm64)." }
  }
}

# ── Per-architecture pins in windows/toolchain-versions.env ─────────────────
# Distribution-And-Packaging.md §7.1 ("windows/toolchain-versions.env
# conventions"), reprobuild-pm:
#
#   * a key without an arch suffix means the x64 leg, unchanged;
#   * a windows-aarch64 pin is a separate key carrying `_WIN_ARM64` right after
#     its component prefix (`OPENSSL_SHA256` -> `OPENSSL_WIN_ARM64_SHA256`);
#   * a version that must match across the two legs has ONE key and no arm64
#     variant ($SharedToolchainVersionKeys);
#   * an arm64 host whose key is absent is refused by name -- there is no
#     fallback from an arm64 key to the x64 one, because an x64 asset on an
#     arm64 host is exactly the emulated toolchain the leg exists to replace.

# Versions both Windows legs must share: the same Nim compiles both, the same
# solver concretizes both (a lock written on one must resolve identically on
# the other), and the same OpenSSL serves both.
$SharedToolchainVersionKeys = @("NIM_VERSION", "CLINGO_VERSION", "OPENSSL_VERSION")

function Get-ToolchainArchPin {
  ## The pin named by $X64Key on x64 and by $Arm64Key on arm64. Throws, naming
  ## the missing key and the consumer, when the resolved arch has no value.
  param(
    [Parameter(Mandatory = $true)][hashtable]$Toolchain,
    [Parameter(Mandatory = $true)][string]$Arch,
    [Parameter(Mandatory = $true)][string]$X64Key,
    [Parameter(Mandatory = $true)][string]$Arm64Key,
    [Parameter(Mandatory = $true)][string]$Consumer
  )

  if ($Arm64Key -notmatch '_WIN_ARM64(_|$)') {
    throw "${Consumer}: '$Arm64Key' is not an arm64 pin key; arm64 keys carry '_WIN_ARM64'."
  }
  $key = switch ($Arch) {
    "x64" { $X64Key }
    "arm64" { $Arm64Key }
    default { throw "${Consumer}: unsupported Windows architecture '$Arch' (expected x64 or arm64)." }
  }
  $value = $Toolchain[$key]
  if ([string]::IsNullOrWhiteSpace($value)) {
    throw ("${Consumer}: $key is missing from windows/toolchain-versions.env, " +
           "and this host resolved to '$Arch'. An arm64 host never falls back " +
           "to an x64 pin.")
  }
  return $value.Trim()
}

function Get-ToolchainPinConventionViolations {
  ## Every way $Toolchain breaks the §7.1 conventions, as messages; empty when
  ## it keeps them. Used by windows/tests/test-toolchain-arch-pins.ps1.
  param([Parameter(Mandatory = $true)][hashtable]$Toolchain)

  $violations = New-Object System.Collections.Generic.List[string]
  foreach ($shared in $SharedToolchainVersionKeys) {
    if ([string]::IsNullOrWhiteSpace($Toolchain[$shared])) {
      $violations.Add("shared version key $shared is missing")
    }
    $component = $shared.Substring(0, $shared.Length - "_VERSION".Length)
    foreach ($variant in @("${component}_WIN_ARM64_VERSION", "${shared}_WIN_ARM64")) {
      if ($Toolchain.ContainsKey($variant)) {
        $violations.Add("$variant must not exist: $shared is shared by both Windows legs")
      }
    }
  }
  foreach ($key in @($Toolchain.Keys | Sort-Object)) {
    $value = "$($Toolchain[$key])"
    if ($key -match 'SHA256$' -and $value -notmatch '^[0-9a-fA-F]{64}$') {
      $violations.Add("$key is not a 64-digit hex sha256: '$value'")
    }
    if ($key -match 'ARM64' -and $key -notmatch '^[A-Z0-9]+(_[A-Z0-9]+)*_WIN_ARM64(_[A-Z0-9]+)*$') {
      $violations.Add("$key names arm64 but does not carry the '_WIN_ARM64' suffix form")
    }
  }
  return ,$violations.ToArray()
}

function Get-ExpectedSha256 {
  param(
    [Parameter(Mandatory = $true)][string]$ShaSource,
    [Parameter(Mandatory = $true)][string]$AssetName
  )

  foreach ($line in ($ShaSource -split "`n")) {
    $trimmed = $line.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
      continue
    }

    if ($trimmed -match "^(?<hash>[A-Fa-f0-9]{64})\s+\*?(?<name>.+)$") {
      if ($Matches.name.Trim() -eq $AssetName) {
        return $Matches.hash.ToLowerInvariant()
      }
    } elseif ($trimmed -match "^[A-Fa-f0-9]{64}$") {
      return $trimmed.ToLowerInvariant()
    }
  }

  throw "Did not find SHA256 entry for '$AssetName'."
}

function Assert-FileSha256 {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Expected
  )

  $actual = (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($actual -ne $Expected.ToLowerInvariant()) {
    throw "Checksum mismatch for '$Path'. Expected '$Expected', got '$actual'."
  }
}

function Download-File {
  param(
    [Parameter(Mandatory = $true)][string]$Url,
    [Parameter(Mandatory = $true)][string]$OutFile
  )

  Invoke-WithRetry -Script {
    Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing
  } | Out-Null
}

function Download-String {
  ## The body of $Url as text. $Attempts and $TimeoutSeconds let a caller that
  ## has another source to try give up on this one quickly; the defaults keep
  ## the six retries every other caller relies on. A $TimeoutSeconds of 0 keeps
  ## Invoke-WebRequest's own default.
  param(
    [Parameter(Mandatory = $true)][string]$Url,
    [ValidateRange(1, 20)][int]$Attempts = 6,
    [ValidateRange(0, 600)][int]$TimeoutSeconds = 0
  )

  $request = @{ Uri = $Url; UseBasicParsing = $true }
  if ($TimeoutSeconds -gt 0) { $request.TimeoutSec = $TimeoutSeconds }
  $content = Invoke-WithRetry -Attempts $Attempts -Script {
    (Invoke-WebRequest @request).Content
  }

  if ($content -is [byte[]]) {
    return [System.Text.Encoding]::UTF8.GetString($content)
  }
  if (
    $content -is [object[]] -and
    $content.Length -gt 0 -and
    $content[0] -is [byte]
  ) {
    return [System.Text.Encoding]::UTF8.GetString([byte[]]$content)
  }

  return [string]$content
}

function New-VerifiedDownloadHttpHandler {
  # Each download owns its handler. Keep construction separate so transport
  # tests can supply authenticated fixture trust while exercising real HTTP I/O.
  # The default uses the platform trust store without validation overrides.
  return (New-Object System.Net.Http.HttpClientHandler)
}

function Download-VerifiedFileFromMirrors {
  param(
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string[]]$Urls,
    [Parameter(Mandatory = $true)][string]$OutFile,
    [Parameter(Mandatory = $true)][ValidatePattern('^[A-Fa-f0-9]{64}$')][string]$ExpectedSha256,
    [ValidateRange(1, 600)][int]$TimeoutSeconds = 60
  )

  # Every source supplies the same pinned bytes. Keep the destination untouched
  # until verification succeeds, and discard failed transfers before trying the
  # next source. One attempt per source avoids spending all retries on an outage.
  $failures = @()
  # .NET Framework follows HTTPS-to-HTTP redirects by default. Resolve them
  # ourselves so the Windows PowerShell 5.1 path enforces the same HTTPS rule.
  # https://learn.microsoft.com/dotnet/api/system.net.http.httpclienthandler.allowautoredirect
  Add-Type -AssemblyName System.Net.Http
  $handler = New-VerifiedDownloadHttpHandler
  $handler.AllowAutoRedirect = $false
  $client = New-Object System.Net.Http.HttpClient($handler)
  # One cancellation deadline per source owns every redirect and the final
  # buffered body. A client timeout alone would restart on each GetAsync.
  $client.Timeout = [Threading.Timeout]::InfiniteTimeSpan
  try {
    foreach ($url in $Urls) {
      $partial = "$OutFile.$([Guid]::NewGuid().ToString('N')).partial"
      $deadline = New-Object Threading.CancellationTokenSource
      $deadline.CancelAfter([TimeSpan]::FromSeconds($TimeoutSeconds))
      try {
        $current = [Uri]::new($url, [UriKind]::Absolute)
        $redirects = 0
        while ($true) {
          # ResponseContentRead includes the entire body in this cancellable
          # operation. The pinned OpenSSL archive is small enough to buffer.
          $response = $client.GetAsync($current, [Net.Http.HttpCompletionOption]::ResponseContentRead,
                                      $deadline.Token).GetAwaiter().GetResult()
          try {
            if ([int]$response.StatusCode -in @(301, 302, 303, 307, 308)) {
              $location = $response.Headers.Location
              if ($null -eq $location -or [string]::IsNullOrWhiteSpace($location.OriginalString)) {
                throw "Redirect from '$current' has a missing or invalid Location."
              }
              $next = [Uri]::new($current, $location.OriginalString)
              if ($next.Scheme -ne 'https') {
                throw "Redirect from '$current' must preserve HTTPS; refused '$next'."
              }
              $redirects++
              if ($redirects -gt 5) { throw "Redirect limit exceeded for '$url'." }
              $current = $next
              continue
            }
            [void]$response.EnsureSuccessStatusCode()
            $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            break
          } finally {
            $response.Dispose()
          }
        }
        $partialPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($partial)
        [IO.File]::WriteAllBytes($partialPath, $bytes)
        Assert-FileSha256 -Path $partial -Expected $ExpectedSha256
        Move-Item -LiteralPath $partial -Destination $OutFile -Force
        return
      } catch {
        $reason = if ($deadline.IsCancellationRequested) {
          "Source deadline exceeded after $TimeoutSeconds seconds."
        } else {
          # Keep the whole chain. HttpClient reports a TLS or certificate
          # failure as the generic "An error occurred while sending the
          # request." and names the cause only in its inner exceptions, so
          # carrying the outermost message alone told the reader nothing and
          # left a trust refusal indistinguishable from a refused connection.
          $parts = @()
          $inner = $_.Exception
          while ($null -ne $inner) {
            if ($parts -notcontains $inner.Message) { $parts += $inner.Message }
            $inner = $inner.InnerException
          }
          $parts -join ' -> '
        }
        $failures += "${url}: $reason"
        Write-Warning "Verified download from '$url' failed. $reason"
      } finally {
        $deadline.Dispose()
        if (Test-Path -LiteralPath $partial) {
          Remove-Item -LiteralPath $partial -Force
        }
      }
    }
    throw "No mirror supplied the pinned archive: $($failures -join '; ')"
  } finally {
    $client.Dispose()
  }
}

function Ensure-CleanDirectory {
  param([Parameter(Mandatory = $true)][string]$Path)

  if (Test-Path $Path) {
    Remove-Item -LiteralPath $Path -Recurse -Force
  }
  New-Item -ItemType Directory -Force -Path $Path | Out-Null
}

function Expand-ZipArchive {
  ## Extract a zip archive into $Destination, which must not already hold any
  ## of the archive's files.
  ##
  ## Reads the archive entry by entry with the .NET zip reader rather than
  ## through the Expand-Archive cmdlet. Windows PowerShell 5.1's
  ## Expand-Archive writes a progress record for every entry, and on a 4-vCPU
  ## CI machine that cost reached about 90 ms per entry when output was
  ## captured: a 12,000-entry toolchain zip took about 40 minutes. The reader
  ## also opens an archive whatever its file name, where Expand-Archive
  ## insisted on `.zip`.
  ##
  ## The loop is ZipFile.ExtractToDirectory's own, written out so that every
  ## write goes through the `\\?\` extended-length form: without the
  ## LongPathsEnabled policy (the Windows ARM64 CI runners do not set it) a
  ## member deeper than MAX_PATH cannot be created otherwise, and the Nim
  ## 2.2.10 zip has one. ExtractToDirectory cannot take a `\\?\` destination,
  ## because the extended namespace does not normalize the `/` in entry names.
  ## The escape check runs on the ordinary spelling, where GetFullPath
  ## resolves `..`; it leaves `..` literal in an extended path. This is the
  ## script repro_core/powershell_zip.nim generates for the tool store; keep
  ## the two in step.
  ## https://learn.microsoft.com/windows/win32/fileio/maximum-file-path-limitation
  ##
  ## Relative paths are resolved against the PowerShell location, not the
  ## process directory .NET would use.
  param(
    [Parameter(Mandatory = $true)][string]$ArchivePath,
    [Parameter(Mandatory = $true)][string]$Destination
  )

  $archive = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ArchivePath)
  $target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  Add-Type -AssemblyName System.IO.Compression
  function ConvertTo-ExtendedPath([string]$p) {
    # Only Windows has the extended-length namespace; elsewhere pwsh reads the
    # prefix as a relative directory literally named `\\?\`.
    if ([System.IO.Path]::DirectorySeparatorChar -ne '\') { return $p }
    if ($p.StartsWith('\\?\')) { return $p }
    if ($p.StartsWith('\\')) { return '\\?\UNC\' + $p.Substring(2) }
    return '\\?\' + $p
  }
  $root = [System.IO.Path]::GetFullPath($target).TrimEnd([char[]]'\/') +
    [System.IO.Path]::DirectorySeparatorChar
  [void][System.IO.Directory]::CreateDirectory((ConvertTo-ExtendedPath $root))
  # ZIP unflagged names use CP437; the encoding overload preserves flagged UTF-8.
  # https://learn.microsoft.com/en-us/dotnet/api/system.io.compression.zipfile.open
  $zip = [System.IO.Compression.ZipFile]::Open($archive,
    [System.IO.Compression.ZipArchiveMode]::Read,
    [System.Text.Encoding]::GetEncoding(437))
  try {
    foreach ($entry in $zip.Entries) {
      $path = [System.IO.Path]::GetFullPath(
        [System.IO.Path]::Combine($root, $entry.FullName))
      if (-not $path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw ('zip entry escapes the destination: ' + $entry.FullName)
      }
      # `\\?\` keeps a trailing `.` or space that an ordinary path drops, so
      # such a segment would land as a directory ordinary paths (Remove-Item
      # in Ensure-CleanDirectory included) cannot address. Refuse it, as the
      # ordinary-path extractors always failed on it.
      foreach ($segment in $entry.FullName.Split([char[]]'/\')) {
        if ($segment -ne '.' -and $segment -ne '..' -and
            ($segment.EndsWith('.') -or $segment.EndsWith(' '))) {
          throw ('zip entry names a path segment Windows cannot address: ' + $entry.FullName)
        }
      }
      $io = ConvertTo-ExtendedPath $path
      if ($entry.Name.Length -eq 0) {
        [void][System.IO.Directory]::CreateDirectory($io)
      } else {
        [void][System.IO.Directory]::CreateDirectory(
          [System.IO.Path]::GetDirectoryName($io))
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $io, $false)
      }
    }
  } finally {
    $zip.Dispose()
  }
}

function Test-BootstrapStepEnabled {
  param([Parameter(Mandatory = $true)][string]$Step)

  $envName = "WINDOWS_DIY_SKIP_$Step"
  $rawValue = [Environment]::GetEnvironmentVariable($envName)
  if ([string]::IsNullOrWhiteSpace($rawValue)) {
    return $true
  }

  $value = $rawValue.Trim().ToLowerInvariant()
  if ($value -in @("1", "true", "yes", "on")) {
    Write-Warning "Skipping bootstrap step '$Step' because $envName=$rawValue."
    return $false
  }

  return $true
}

function ConvertTo-InstallRelativePath {
  param(
    [Parameter(Mandatory = $true)][string]$AbsolutePath,
    [Parameter(Mandatory = $true)][string]$Root
  )

  $absoluteRoot = [System.IO.Path]::GetFullPath($Root)
  $absoluteTarget = [System.IO.Path]::GetFullPath($AbsolutePath)
  $rootPrefix = if ($absoluteRoot.EndsWith([System.IO.Path]::DirectorySeparatorChar)) { $absoluteRoot } else { "$absoluteRoot\" }

  if (-not $absoluteTarget.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Expected path '$absoluteTarget' to be under install root '$absoluteRoot'."
  }

  return $absoluteTarget.Substring($rootPrefix.Length).Replace("\", "/")
}

function Get-Sha256HexForString {
  param([Parameter(Mandatory = $true)][string]$Value)

  $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
  $hashBytes = [System.Security.Cryptography.SHA256]::HashData($bytes)
  return [System.Convert]::ToHexString($hashBytes).ToLowerInvariant()
}

function Read-KeyValueFile {
  param([Parameter(Mandatory = $true)][string]$Path)

  $result = @{}
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    return $result
  }

  foreach ($line in (Get-Content -LiteralPath $Path)) {
    if ([string]::IsNullOrWhiteSpace($line)) {
      continue
    }
    $trimmed = $line.Trim()
    if ($trimmed.StartsWith("#")) {
      continue
    }
    $separatorIndex = $trimmed.IndexOf("=")
    if ($separatorIndex -lt 1) {
      continue
    }
    $key = $trimmed.Substring(0, $separatorIndex).Trim()
    $value = $trimmed.Substring($separatorIndex + 1).Trim()
    if (-not [string]::IsNullOrWhiteSpace($key)) {
      $result[$key] = $value
    }
  }

  return $result
}

function Write-KeyValueFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][hashtable]$Values
  )

  $lines = New-Object System.Collections.Generic.List[string]
  foreach ($key in ($Values.Keys | Sort-Object)) {
    $lines.Add("$key=$($Values[$key])")
  }

  $targetDirectory = Split-Path -Parent $Path
  if (-not [string]::IsNullOrWhiteSpace($targetDirectory)) {
    New-Item -ItemType Directory -Force -Path $targetDirectory | Out-Null
  }

  Set-Content -LiteralPath $Path -Value $lines -Encoding ASCII
}

function Test-KeyValueFileMatches {
  param(
    [Parameter(Mandatory = $true)][hashtable]$Expected,
    [Parameter(Mandatory = $true)][hashtable]$Actual
  )

  foreach ($key in $Expected.Keys) {
    if (-not $Actual.ContainsKey($key)) {
      return $false
    }
    if ([string]$Actual[$key] -ne [string]$Expected[$key]) {
      return $false
    }
  }
  return $true
}

function Get-WindowsTarExe {
  $systemTar = Join-Path $env:SystemRoot "System32/tar.exe"
  if (Test-Path $systemTar) {
    return $systemTar
  }

  $tarCommand = Get-Command tar -ErrorAction SilentlyContinue
  if ($null -ne $tarCommand -and -not [string]::IsNullOrWhiteSpace($tarCommand.Source)) {
    return $tarCommand.Source
  }

  throw "Unable to find tar.exe. Required to extract ct-remote archives."
}

function Get-SevenZipExe {
  $commands = @("7z", "7za", "7zr")
  foreach ($commandName in $commands) {
    $command = Get-Command $commandName -ErrorAction SilentlyContinue
    if ($null -ne $command -and -not [string]::IsNullOrWhiteSpace($command.Source)) {
      return $command.Source
    }
  }

  $candidateRoots = @(
    ${env:ProgramFiles},
    ${env:ProgramFiles(x86)}
  ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

  foreach ($root in $candidateRoots) {
    $candidate = Join-Path $root "7-Zip/7z.exe"
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
      return $candidate
    }
  }

  throw "Unable to find 7-Zip (7z.exe/7za/7zr). Required to extract .7z toolchain archives."
}

function Get-BashExe {
  $bashCommand = Get-Command bash -ErrorAction SilentlyContinue
  if ($null -eq $bashCommand -or [string]::IsNullOrWhiteSpace($bashCommand.Source)) {
    throw "bash is required for Tup source bootstrap but was not found on PATH. Install Git Bash/MSYS2 and retry."
  }
  return $bashCommand.Source
}

# `bash` that can run this repository's POSIX scripts on the HOST.
#
# Windows makes "the bash on PATH" a real trap: `C:\Windows\System32\bash.exe`
# (the WSL launcher, also surfaced via the WindowsApps alias) is on PATH by
# DEFAULT and shadows Git Bash. On a host with no WSL distro installed it does
# not fail as "bash is missing" -- it prints a WSL advertisement, exits
# non-zero, and the caller dies with a message about distributions that has
# nothing to do with reprobuild. Git ships the bash we want, so it is resolved
# from git's own installation. `env.ps1` uses these to put that bash on PATH;
# `scripts/release/package_windows_release.ps1` uses them to run the release
# source staging with it.
function Get-CommandSourceOrEmpty {
  param([string]$Name)
  $cmd = Get-Command $Name -ErrorAction SilentlyContinue
  if ($null -eq $cmd) { return "" }
  if ($cmd.CommandType -eq "Alias") { return $cmd.Definition }
  return $cmd.Source
}

function Test-UsableBash {
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
  if (-not (Test-Path -LiteralPath $Path)) { return $false }
  # The WSL launcher lives in System32 / WindowsApps and is never the bash we
  # want here, even when a distro IS installed: the build must run against the
  # host filesystem with the host toolchain on PATH, not inside a Linux VM.
  $dir = Split-Path -Parent $Path
  if ($dir -match '\\(System32|SysWOW64|WindowsApps)$') { return $false }
  return $true
}

function Resolve-GitBashDir {
  # `git.exe` lives in `<root>\cmd` (or `<root>\bin`); bash sits in
  # `<root>\bin\bash.exe` for every supported layout (Git for Windows,
  # scoop, winget).
  $git = Get-Command git -ErrorAction SilentlyContinue
  if ($null -eq $git) { return "" }
  $gitExe = if ($git.CommandType -eq "Alias") { $git.Definition } else { $git.Source }
  if ([string]::IsNullOrWhiteSpace($gitExe)) { return "" }
  $root = Split-Path -Parent (Split-Path -Parent $gitExe)
  foreach ($candidate in @((Join-Path $root "bin"), (Join-Path $root "usr\bin"))) {
    if (Test-Path -LiteralPath (Join-Path $candidate "bash.exe")) {
      return $candidate
    }
  }
  return ""
}

function Resolve-UsableBashExe {
  # The bash on PATH when it is usable, otherwise git's own; "" when neither.
  $current = Get-CommandSourceOrEmpty 'bash'
  if (Test-UsableBash $current) { return $current }
  $gitBashDir = Resolve-GitBashDir
  if ($gitBashDir) { return (Join-Path $gitBashDir "bash.exe") }
  return ""
}

function ConvertTo-BashPath {
  param([Parameter(Mandatory = $true)][string]$WindowsPath)

  $normalized = [System.IO.Path]::GetFullPath($WindowsPath).Replace("\", "/")
  if ($normalized -match '^(?<drive>[A-Za-z]):(?<rest>/.*)$') {
    return "/$($Matches.drive.ToLowerInvariant())$($Matches.rest)"
  }
  return $normalized
}

function Resolve-GitRefToRevision {
  param(
    [Parameter(Mandatory = $true)][string]$Repository,
    [Parameter(Mandatory = $true)][string]$RefName
  )

  if ($RefName -match '^[A-Fa-f0-9]{40}$') {
    return $RefName.ToLowerInvariant()
  }

  $gitCommand = Get-Command git -ErrorAction SilentlyContinue
  if ($null -eq $gitCommand -or [string]::IsNullOrWhiteSpace($gitCommand.Source)) {
    throw "git is required for source bootstrap but was not found on PATH."
  }

  $revisionOutput = & $gitCommand.Source ls-remote --refs $Repository $RefName 2>$null
  if ($LASTEXITCODE -ne 0) {
    throw "Failed to resolve git ref '$RefName' for '$Repository'."
  }

  $firstLine = ($revisionOutput | Select-Object -First 1)
  $firstLine = ([string]$firstLine).Trim()
  if ([string]::IsNullOrWhiteSpace($firstLine)) {
    throw "Ref '$RefName' did not resolve to a revision for '$Repository'."
  }

  $parts = $firstLine -split '\s+'
  if ($parts.Length -lt 1 -or $parts[0] -notmatch '^[A-Fa-f0-9]{40}$') {
    throw "Unexpected ls-remote output while resolving '$RefName' for '$Repository': $firstLine"
  }

  return $parts[0].ToLowerInvariant()
}

function Get-FlakeLockedGithubNode {
  param(
    [Parameter(Mandatory = $true)][string]$FlakeLockPath,
    [Parameter(Mandatory = $true)][string]$NodeName
  )

  if (-not (Test-Path -LiteralPath $FlakeLockPath -PathType Leaf)) {
    throw "Expected flake lock file at '$FlakeLockPath'."
  }

  $flakeLock = Get-Content -LiteralPath $FlakeLockPath -Raw | ConvertFrom-Json
  if ($null -eq $flakeLock -or $null -eq $flakeLock.nodes) {
    throw "flake.lock at '$FlakeLockPath' does not contain a nodes table."
  }

  $node = $flakeLock.nodes.$NodeName
  if ($null -eq $node -or $null -eq $node.locked) {
    throw "flake.lock is missing node '$NodeName' or its locked entry."
  }

  if ([string]$node.locked.type -ne "github") {
    throw "flake.lock node '$NodeName' must be github-locked. Found type '$($node.locked.type)'."
  }

  $owner = [string]$node.locked.owner
  $repo = [string]$node.locked.repo
  $rev = [string]$node.locked.rev
  if (
    [string]::IsNullOrWhiteSpace($owner) -or
    [string]::IsNullOrWhiteSpace($repo) -or
    [string]::IsNullOrWhiteSpace($rev)
  ) {
    throw "flake.lock node '$NodeName' must include locked owner/repo/rev."
  }

  return @{
    owner = $owner
    repo = $repo
    rev = $rev
    url = "https://github.com/$owner/$repo.git"
  }
}

function Resolve-AbsolutePathWithBase {
  param(
    [Parameter(Mandatory = $true)][string]$PathValue,
    [Parameter(Mandatory = $true)][string]$BasePath
  )

  $expanded = [Environment]::ExpandEnvironmentVariables($PathValue)
  if ([System.IO.Path]::IsPathRooted($expanded)) {
    return [System.IO.Path]::GetFullPath($expanded)
  }

  return [System.IO.Path]::GetFullPath((Join-Path $BasePath $expanded))
}

function Get-TupMsys2PackageList {
  param([Parameter(Mandatory = $true)][hashtable]$Toolchain)

  $packagesRaw = [Environment]::GetEnvironmentVariable("TUP_WINDOWS_MSYS2_PACKAGES")
  if ([string]::IsNullOrWhiteSpace($packagesRaw)) {
    $packagesRaw = $Toolchain["TUP_MSYS2_PACKAGES"]
  }
  $packages = @($packagesRaw.Split(" ", [System.StringSplitOptions]::RemoveEmptyEntries))
  if ($packages.Count -eq 0) {
    throw "TUP Windows MSYS2 package list is empty. Set TUP_WINDOWS_MSYS2_PACKAGES or add TUP_MSYS2_PACKAGES to toolchain-versions.env."
  }
  return $packages
}

function Ensure-TupMsys2BuildPrereqs {
  param(
    [Parameter(Mandatory = $true)][string]$Root,
    [Parameter(Mandatory = $true)][hashtable]$Toolchain
  )

  $versionRaw = [Environment]::GetEnvironmentVariable("TUP_WINDOWS_MSYS2_BASE_VERSION")
  if ([string]::IsNullOrWhiteSpace($versionRaw)) {
    $versionRaw = $Toolchain["TUP_MSYS2_BASE_VERSION"]
  }
  $version = $versionRaw.Trim()
  if ($version -notmatch '^[0-9]{8}$') {
    throw "Invalid TUP_WINDOWS_MSYS2_BASE_VERSION '$versionRaw'. Expected YYYYMMDD."
  }

  $expectedShaRaw = [Environment]::GetEnvironmentVariable("TUP_WINDOWS_MSYS2_BASE_X64_SHA256")
  if ([string]::IsNullOrWhiteSpace($expectedShaRaw)) {
    $expectedShaRaw = $Toolchain["TUP_MSYS2_BASE_X64_SHA256"]
  }
  $expectedSha = $expectedShaRaw.Trim().ToLowerInvariant()
  if ($expectedSha -notmatch '^[A-Fa-f0-9]{64}$') {
    throw "Invalid TUP_WINDOWS_MSYS2_BASE_X64_SHA256 value '$expectedShaRaw'."
  }

  $msys2Root = Join-Path $Root "tup/msys2/$version"
  $msysInstallRoot = Join-Path $msys2Root "msys64"
  $msysBashExe = Join-Path $msysInstallRoot "usr/bin/bash.exe"
  $archiveName = "msys2-base-x86_64-$version.tar.xz"
  $baseUrl = "https://github.com/msys2/msys2-installer/releases/download/$($version.Substring(0,4))-$($version.Substring(4,2))-$($version.Substring(6,2))"
  $assetUrl = "$baseUrl/$archiveName"
  $shaUrl = "$assetUrl.sha256"
  $archivePath = Join-Path $env:TEMP $archiveName
  $installMetaFile = Join-Path $msys2Root "msys2.install.meta"
  $packages = Get-TupMsys2PackageList -Toolchain $Toolchain
  $packageList = ($packages -join " ")

  $expectedMetadata = @{
    tup_msys2_version = $version
    tup_msys2_archive_sha256 = $expectedSha
    tup_msys2_packages = $packageList
  }

  if ((Test-Path -LiteralPath $msysBashExe -PathType Leaf) -and (Test-Path -LiteralPath $installMetaFile -PathType Leaf)) {
    $installedMetadata = Read-KeyValueFile -Path $installMetaFile
    if (Test-KeyValueFileMatches -Expected $expectedMetadata -Actual $installedMetadata) {
      return @{
        root = $msysInstallRoot
        bashExe = $msysBashExe
        metadata = $expectedMetadata
      }
    }
  }

  Download-File -Url $assetUrl -OutFile $archivePath
  try {
    Assert-FileSha256 -Path $archivePath -Expected $expectedSha
  } catch {
    $shaText = Download-String -Url $shaUrl
    $shaFromSidecar = Get-ExpectedSha256 -ShaSource $shaText -AssetName $archiveName
    if ($shaFromSidecar -ne $expectedSha) {
      throw "Pinned TUP MSYS2 SHA mismatch for '$archiveName'. toolchain pin: $expectedSha, sidecar: $shaFromSidecar"
    }
    throw
  }

  Ensure-CleanDirectory -Path $msys2Root
  New-Item -ItemType Directory -Force -Path $msys2Root | Out-Null
  $tarExe = Get-WindowsTarExe
  # Keep native command output visible in the console while preventing it from
  # becoming function pipeline output (which would corrupt the hashtable return value).
  & $tarExe -xJf $archivePath -C $msys2Root | Out-Host
  if ($LASTEXITCODE -ne 0) {
    throw "Failed to extract MSYS2 Tup prerequisite archive '$archivePath'."
  }
  if (-not (Test-Path -LiteralPath $msysBashExe -PathType Leaf)) {
    throw "MSYS2 Tup prerequisite bootstrap did not produce '$msysBashExe'."
  }

  $packageArgs = ($packages | ForEach-Object { $_.Trim() }) -join " "
  $packageInstallCommand = "set -euo pipefail; pacman -Sy --noconfirm --needed $packageArgs"
  & $msysBashExe -lc $packageInstallCommand | Out-Host
  if ($LASTEXITCODE -ne 0) {
    throw "Failed to install Tup MSYS2 prerequisite packages ($packageArgs)."
  }

  $mingwGccExe = Join-Path $msysInstallRoot "mingw64/bin/gcc.exe"
  $mingwPkgConfigExe = Join-Path $msysInstallRoot "mingw64/bin/pkg-config.exe"
  $msysMakeExe = Join-Path $msysInstallRoot "usr/bin/make.exe"
  if (-not (Test-Path -LiteralPath $mingwGccExe -PathType Leaf)) {
    throw "MSYS2 Tup prerequisite install is incomplete. Missing MinGW compiler at '$mingwGccExe'."
  }
  if (-not (Test-Path -LiteralPath $mingwPkgConfigExe -PathType Leaf)) {
    throw "MSYS2 Tup prerequisite install is incomplete. Missing MinGW pkg-config at '$mingwPkgConfigExe'."
  }
  if (-not (Test-Path -LiteralPath $msysMakeExe -PathType Leaf)) {
    throw "MSYS2 Tup prerequisite install is incomplete. Missing make at '$msysMakeExe'."
  }

  Write-KeyValueFile -Path $installMetaFile -Values $expectedMetadata
  return @{
    root = $msysInstallRoot
    bashExe = $msysBashExe
    metadata = $expectedMetadata
  }
}
