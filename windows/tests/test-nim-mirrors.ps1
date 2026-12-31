# test-nim-mirrors.ps1 -- the x64 Nim prebuilt download falls through to its
# second address, and NIM_WIN_X64_SHA256 decides for every source.
#
# Real socket, filesystem, hash and extraction controls against a loopback HTTP
# origin. The origin is deliberately controlled: a public address cannot be made
# to refuse connections, stall or serve wrong bytes on demand. Two functions are
# substituted, and only these two:
#   - Get-NimPrebuiltX64Sources, to point the download at that origin. A test of
#     it as shipped (the two public addresses, in order) runs first.
#   - Get-NimCompilerVersion, which runs `nim.exe --version`. A runnable Nim
#     cannot be fabricated as a fixture, and the version check is not what this
#     test is about; everything before and after it is the production code.
# Ensure-NimPrebuilt, Get-NimPrebuiltArchive, the downloader, SHA256, the zip
# extraction, the PE machine check and the install metadata are the production
# implementations. The fixture nim.exe is a minimal PE32+ header of the x64
# machine (no code), because the production check refuses anything else.
# Runs under Windows PowerShell 5.1 and under pwsh, including pwsh on Linux.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../toolchain-utils.ps1')
. (Join-Path $PSScriptRoot '../ensure-nim.ps1')

$version = '2.2.8'
$asset = "nim-$version`_x64.zip"

function Require([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw $Message }
}
function Assert-Rejected([scriptblock]$Operation, [string]$Pattern) {
  try { & $Operation | Out-Null } catch {
    if ($_.Exception.Message -notmatch $Pattern) { throw }
    return
  }
  throw "Expected rejection matching '$Pattern'."
}
function New-FixturePeBytes {
  ## The smallest PE32+ image Get-PeMachine reads: an MZ header whose e_lfanew
  ## (0x3c) points at "PE\0\0", the x64 machine (0x8664,
  ## https://learn.microsoft.com/windows/win32/debug/pe-format#machine-types)
  ## and a PE32+ optional header magic (0x20B).
  $bytes = New-Object byte[] 512
  $bytes[0] = 0x4D; $bytes[1] = 0x5A
  [BitConverter]::GetBytes([int]0x40).CopyTo($bytes, 0x3c)
  [BitConverter]::GetBytes([uint32]0x4550).CopyTo($bytes, 0x40)
  [BitConverter]::GetBytes([uint16]0x8664).CopyTo($bytes, 0x44)
  [BitConverter]::GetBytes([uint16]0x20B).CopyTo($bytes, 0x40 + 24)
  return ,$bytes
}
function Get-ClosedLoopbackPort {
  ## A port nothing listens on: bind one, then release it. A connection to it
  ## is refused, which is how an unreachable first address looks to the client.
  $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
  $probe.Start()
  $port = $probe.LocalEndpoint.Port
  $probe.Stop()
  return $port
}

# As shipped: nim-lang.org first, then the nim-lang/website `downloads` release,
# for the archive and for its sidecar. Checked before the substitution below.
$shipped = Get-NimPrebuiltX64Sources -Asset $asset
Require (@($shipped.ArchiveUrls).Count -eq 2) 'Expected two archive sources.'
Require ($shipped.ArchiveUrls[0] -eq "https://nim-lang.org/download/$asset") "First archive source is '$($shipped.ArchiveUrls[0])'."
Require ($shipped.ArchiveUrls[1] -eq "https://github.com/nim-lang/website/releases/download/downloads/$asset") "Second archive source is '$($shipped.ArchiveUrls[1])'."
Require ($shipped.SidecarUrls[0] -eq "https://nim-lang.org/download/$asset.sha256") "First sidecar source is '$($shipped.SidecarUrls[0])'."
Require ($shipped.SidecarUrls[1] -eq "https://github.com/nim-lang/website/releases/download/downloads/$asset.sha256") "Second sidecar source is '$($shipped.SidecarUrls[1])'."
Write-Host 'PASS: the x64 archive and sidecar have nim-lang.org first and the GitHub release second'

$work = Join-Path ([IO.Path]::GetTempPath()) "repro-nim-mirror-controls-$([Guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $work | Out-Null
$server = $null
$savedTemp = $env:TEMP
try {
  # Ensure-NimPrebuilt stages the archive under $env:TEMP, which pwsh on Linux
  # does not set; give it a folder of this run on every platform.
  $env:TEMP = Join-Path $work 'temp'
  New-Item -ItemType Directory -Path $env:TEMP | Out-Null

  $payload = Join-Path $work 'payload'
  $exe = Join-Path $payload "nim-$version/bin/nim.exe"
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $exe) | Out-Null
  [IO.File]::WriteAllBytes($exe, (New-FixturePeBytes))
  $archive = Join-Path $work $asset
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [IO.Compression.ZipFile]::CreateFromDirectory($payload, $archive)
  $sha = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()

  $requests = Join-Path $work 'requests.log'
  $portFile = Join-Path $work 'port'
  $server = Start-Job -ArgumentList $archive, $asset, $sha, $requests, $portFile -ScriptBlock {
    param($Archive, $Asset, $Sha, $Requests, $PortFile)
    $ErrorActionPreference = 'Stop'
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    # A stalled connection is held open here, not slept on: the origin serves
    # one connection at a time, so sleeping would also stall the next source.
    $held = [Collections.Generic.List[object]]::new()
    try {
      [IO.File]::WriteAllText($PortFile, [string]$listener.LocalEndpoint.Port)
      while ($true) {
        if (-not $listener.Pending()) { Start-Sleep -Milliseconds 10; continue }
        $client = $listener.AcceptTcpClient()
        try {
          $stream = $client.GetStream()
          $stream.ReadTimeout = 5000
          $stream.WriteTimeout = 5000
          $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::ASCII, $false, 1024, $true)
          try {
            $request = $reader.ReadLine()
            if ($null -eq $request) { continue }
            $path = ($request -split ' ')[1]
            while (-not [string]::IsNullOrEmpty($reader.ReadLine())) { }
          } finally { $reader.Dispose() }
          [IO.File]::AppendAllText($Requests, "$path`n")
          # /<kind>/<file>: good serves the pinned archive and a matching
          # sidecar, bad a wrong archive, wrongsha a sidecar naming another
          # hash, missing a 404 and stall a header and then nothing, with the
          # connection left open.
          $kind = ($path -split '/')[1]
          $isSidecar = $path.EndsWith('.sha256')
          $code = '200 OK'
          if ($isSidecar) {
            $hash = if ($kind -eq 'wrongsha') { '0' * 64 } else { $Sha }
            $bytes = [Text.Encoding]::ASCII.GetBytes("$hash  $Asset`n")
          } else {
            $bytes = [IO.File]::ReadAllBytes($Archive)
          }
          if ($kind -eq 'bad' -and -not $isSidecar) { $bytes = [Text.Encoding]::ASCII.GetBytes('wrong archive') }
          if ($kind -eq 'missing') { $code = '404 Not Found'; $bytes = [Text.Encoding]::ASCII.GetBytes('no') }
          $header = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $code`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n")
          $stream.Write($header, 0, $header.Length)
          if ($kind -eq 'stall') { $held.Add($client); $client = $null; continue }
          $stream.Write($bytes, 0, $bytes.Length)
        } finally {
          if ($null -ne $client) { $client.Dispose() }
        }
      }
    } finally {
      foreach ($stalled in $held) { $stalled.Dispose() }
      $listener.Stop()
    }
  }
  # A background job takes about 15 s to start on some Linux hosts.
  $deadline = [DateTime]::UtcNow.AddSeconds(60)
  while (-not (Test-Path -LiteralPath $portFile)) {
    if ([DateTime]::UtcNow -gt $deadline) { throw "Fixture origin did not start: $(Receive-Job $server -ErrorAction Continue 2>&1)" }
    Start-Sleep -Milliseconds 50
  }
  $base = "http://127.0.0.1:$([IO.File]::ReadAllText($portFile).Trim())"
  $dead = "http://127.0.0.1:$(Get-ClosedLoopbackPort)"
  $pins = @{ NIM_VERSION = $version; NIM_WIN_X64_SHA256 = $sha }

  # The substitutions named in the header. $script:Archive/SidecarBases is set
  # per case.
  function Get-NimPrebuiltX64Sources {
    param([Parameter(Mandatory = $true)][string]$Asset)
    return @{
      ArchiveUrls = @($script:ArchiveBases | ForEach-Object { "$_/$Asset" })
      SidecarUrls = @($script:SidecarBases | ForEach-Object { "$_/$Asset.sha256" })
    }
  }
  function Get-NimCompilerVersion {
    param([Parameter(Mandatory = $true)][string]$NimExe)
    Require (Test-Path -LiteralPath $NimExe) "Version probe of a missing '$NimExe'."
    return $version
  }

  function Invoke-Case([string]$Name, [string[]]$ArchiveBases, [string[]]$SidecarBases) {
    $script:ArchiveBases = $ArchiveBases
    $script:SidecarBases = $SidecarBases
    $root = Join-Path $work "root-$Name"
    $result = Ensure-NimPrebuilt -Root $root -Arch 'x64' -Toolchain $pins
    return @{ root = $root; result = $result }
  }
  function Get-InstalledNimExe([string]$Root) {
    return (Join-Path $Root "nim/$version/prebuilt/nim-$version/bin/nim.exe")
  }
  function Assert-NothingInstalled([string]$Root) {
    Require (-not (Test-Path -LiteralPath (Get-InstalledNimExe $Root))) "A refused archive was installed under '$Root'."
    Require (-not (Test-Path -LiteralPath (Join-Path $env:TEMP $asset))) 'A refused archive was left in TEMP.'
    Require (@(Get-ChildItem -LiteralPath $env:TEMP -Filter '*.partial').Count -eq 0) 'A failed transfer left a partial file.'
  }

  # 1. First address refuses the connection, the second is right: installed.
  $case = Invoke-Case 'fallback' @($dead, "$base/good") @($dead, "$base/good")
  Require (Test-Path -LiteralPath (Get-InstalledNimExe $case.root)) 'Fallback did not install nim.exe.'
  $source = (Get-Content -LiteralPath (Join-Path $case.root "nim/$version/prebuilt/nim.source") | Select-Object -First 1).Trim()
  Require ($source -eq "prebuilt|asset=$asset|sha256=$sha") "nim.source records '$source'; the source address must not enter it."
  Require ($case.result.metadata.nim_archive_sha256 -eq $sha) 'Install metadata does not carry the pinned SHA256.'
  Write-Host 'PASS: an unreachable first address falls through to the second, which installs'

  # 2. The second address serves a wrong archive: refused, nothing installed.
  $root = Join-Path $work 'root-wrong-archive'
  $script:ArchiveBases = @($dead, "$base/bad"); $script:SidecarBases = @("$base/good")
  Assert-Rejected { Ensure-NimPrebuilt -Root $root -Arch 'x64' -Toolchain $pins } 'No mirror supplied the pinned archive'
  Assert-NothingInstalled $root
  Write-Host 'PASS: a wrong archive from the second address is refused against the pin'

  # 3. No source supplies the sidecar: the pin decides, and the install goes on.
  $case = Invoke-Case 'no-sidecar' @("$base/good") @($dead, "$base/missing")
  Require (Test-Path -LiteralPath (Get-InstalledNimExe $case.root)) 'A missing sidecar stopped an archive that matches the pin.'
  Write-Host 'PASS: a missing sidecar does not fail an archive that matches the pin'

  # 4. A sidecar is fetched and names another hash: refused, nothing installed.
  #    Its archive is right, so only the sidecar can refuse it.
  $root = Join-Path $work 'root-wrong-sidecar'
  $script:ArchiveBases = @("$base/good"); $script:SidecarBases = @("$base/wrongsha", "$base/good")
  Assert-Rejected { Ensure-NimPrebuilt -Root $root -Arch 'x64' -Toolchain $pins } 'does not match upstream sidecar'
  Assert-NothingInstalled $root
  Write-Host 'PASS: a fetched sidecar that differs from the pin refuses the archive'

  # 5. A first address that accepts and then stalls costs one bounded attempt,
  #    not six retries, before the second is tried.
  $out = Join-Path $work 'stall.zip'
  $clock = [Diagnostics.Stopwatch]::StartNew()
  Get-NimPrebuiltArchive -ArchiveUrls @("$base/stall/$asset", "$base/good/$asset") `
    -SidecarUrls @("$base/good/$asset.sha256") -Asset $asset -ExpectedSha256 $sha `
    -OutFile $out -TimeoutSeconds 2
  $clock.Stop()
  Require ((Get-FileHash -LiteralPath $out -Algorithm SHA256).Hash.ToLowerInvariant() -eq $sha) 'Stall fallback produced the wrong archive.'
  Require ($clock.Elapsed.TotalSeconds -lt 15) "The second address came after $([int]$clock.Elapsed.TotalSeconds) s."
  $seen = @(Get-Content -LiteralPath $requests)
  Require (@($seen | Where-Object { $_ -eq "/stall/$asset" }).Count -eq 1) 'The stalled first address was tried more than once.'
  Write-Host "PASS: a stalled first address is given up after one bounded attempt ($([int]$clock.Elapsed.TotalSeconds) s)"
} finally {
  $env:TEMP = $savedTemp
  if ($null -ne $server) {
    Stop-Job $server -ErrorAction SilentlyContinue
    Remove-Job $server -Force -ErrorAction SilentlyContinue
  }
  Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host 'test-nim-mirrors: all checks passed'
