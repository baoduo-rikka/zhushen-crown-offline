<#
  proto-run.ps1 -- pure-LuaJIT unit-test runner for the protocol layer (proto-dev).
  (ASCII-only on purpose: Windows PowerShell 5.1 parses .ps1 as ANSI unless a UTF-8
   BOM is present, and the edit tooling rewrites files without a BOM.)

  WHY THIS WRAPPER EXISTS
    MSVCRT interprets fopen() path bytes using the *ANSI code page* (936/GBK here),
    while our .lua sources are UTF-8. Hard-coding Chinese path literals inside Lua
    makes fopen fail with EILSEQ and require() breaks. PowerShell holds paths as
    UTF-16 and SetEnvironmentVariable makes the CRT emit ANSI bytes, which is what
    the filesystem wants. => paths are injected as env vars; Lua only reads os.getenv.

  USAGE
    powershell -NoProfile -ExecutionPolicy Bypass -File proto-run.ps1
    powershell ... -File proto-run.ps1 -Filter frame     # substring filter
    powershell ... -File proto-run.ps1 -List             # show what would run
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Filter = "",
    [switch]$List
)

$ErrorActionPreference = "Stop"

# ---- Locate workspace dirs (PowerShell side: Unicode-safe) ----
$TestsDir   = $PSScriptRoot
$OfflineDir = Split-Path -Parent $TestsDir
$RootDir    = Split-Path -Parent $OfflineDir

# The "server" dir is discovered by probing, not by hard-coding a Chinese name.
$ServerDir = $null
foreach ($d in Get-ChildItem -Path $OfflineDir -Directory) {
    if ((Test-Path (Join-Path $d.FullName "protocol")) -or
        (Test-Path (Join-Path $d.FullName "core")) -or
        (Test-Path (Join-Path $d.FullName "logic"))) {
        $ServerDir = $d.FullName
        break
    }
}
if (-not $ServerDir) { $ServerDir = Join-Path $OfflineDir "server" }

# The decrypted client sources are discovered via a probe file.
$probeRel = "decrypted\assets\src\protobuf\protobuf.dec"
$DecParent = $null
if (Test-Path (Join-Path $RootDir $probeRel)) {
    $DecParent = $RootDir
} else {
    foreach ($d in Get-ChildItem -Path $RootDir -Directory) {
        if (Test-Path (Join-Path $d.FullName $probeRel)) { $DecParent = $d.FullName; break }
    }
}
if (-not $DecParent) {
    Write-Error "Cannot find decrypted sources (probed '$probeRel' under $RootDir)"
    exit 2
}
$Decrypted = Join-Path $DecParent "decrypted"
if (-not (Test-Path (Join-Path $Decrypted "assets\src\protobuf\protobuf.dec"))) {
    Write-Error "Probe file missing under $Decrypted"
    exit 2
}

# ---- Locate luajit ----
$LuaJit = $env:ZS_LUAJIT
if (-not $LuaJit -or -not (Test-Path $LuaJit)) {
    $c = Get-Command luajit -ErrorAction SilentlyContinue
    if ($c) { $LuaJit = $c.Source } else { $LuaJit = $null }
}
if (-not $LuaJit) {
    Write-Error "luajit.exe not found. Set ZS_LUAJIT to its full path."
    exit 2
}

# ---- Inject paths for Lua ----
$env:ZS_ROOT      = $RootDir
$env:ZS_OFFLINE   = $OfflineDir
$env:ZS_TESTS     = $TestsDir
$env:ZS_SERVER    = $ServerDir
$env:ZS_DECRYPTED = $Decrypted

Write-Host "luajit    : $LuaJit"
& $LuaJit -v 2>&1 | ForEach-Object { Write-Host "            $_" }
Write-Host "SERVER    : $ServerDir"
Write-Host "TESTS     : $TestsDir"
Write-Host ""

# ---- Collect proto-*.lua tests (helpers excluded) ----
$helpers = @("proto-env.lua")
$scripts = Get-ChildItem -Path $TestsDir -Filter "proto-*.lua" -File |
    Where-Object { $helpers -notcontains $_.Name } |
    Sort-Object Name
if ($Filter -ne "") {
    $scripts = $scripts | Where-Object { $_.Name -like "*$Filter*" }
}

if ($List) {
    $scripts | ForEach-Object { Write-Host $_.Name }
    exit 0
}
if (-not $scripts -or @($scripts).Count -eq 0) {
    Write-Host "No matching proto-* test scripts (Filter='$Filter')"
    exit 1
}

# ---- Run ----
$results = @()
foreach ($s in @($scripts)) {
    Write-Host ("=" * 72)
    Write-Host "RUN  $($s.Name)"
    Write-Host ("=" * 72)
    & $LuaJit $s.FullName
    $code = $LASTEXITCODE
    $results += [pscustomobject]@{ Script = $s.Name; ExitCode = $code }
    Write-Host ""
}

Write-Host ("=" * 72)
Write-Host "SUMMARY"
Write-Host ("=" * 72)
$fail = 0
foreach ($r in $results) {
    $tag = "PASS"
    if ($r.ExitCode -ne 0) { $tag = "FAIL"; $fail++ }
    Write-Host ("  {0}  {1}  (exit={2})" -f $tag, $r.Script, $r.ExitCode)
}
Write-Host ""
if ($fail -eq 0) {
    Write-Host "ALL PASS: $($results.Count) script(s)"
    exit 0
} else {
    Write-Host "FAILED: $fail / $($results.Count) script(s)"
    exit 1
}
