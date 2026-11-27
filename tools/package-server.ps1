# package-server.ps1 - build a Forge Studio server package (zip) from a local
# AzerothCore build tree. The SAME layout is produced by the GitHub Actions
# workflow (forge-studio\ci\forge-server-package.yml) so the Server Setup wizard
# installs either interchangeably.
#
# Package layout (zip root mirrors the AC Windows Release convention -
# worldserver runs with the install root as cwd):
#   manifest.json                    package identity + layout marker
#   worldserver.exe / authserver.exe
#   *.dll                            the MySQL/OpenSSL runtime this build was
#                                    LINKED against (see Resolve-RuntimeDlls)
#   configs\*.conf.dist              templates only - NEVER live .conf files
#   configs\modules\*.conf.dist
#   lua_scripts\extensions\...       Eluna runtime extensions (no user scripts)
#   source\data\sql\base|updates|custom   consumed by the worldserver DBUpdater
#                                    (SourceDirectory points at source\)
#   source\modules\<folder>\data\sql\db-*  the same, for each shipped module
#
# Usage:
#   powershell -File tools\package-server.ps1
#   powershell -File tools\package-server.ps1 -CoreRoot C:\Azerothcore -OutDir D:\packs

param(
    [string]$CoreRoot = "C:\Azerothcore",
    [string]$BuildDir = "",
    [string]$OutDir   = "",
    [string]$Name     = "AzerothCore + Eluna (Forge)"
)

$ErrorActionPreference = "Stop"

if ($BuildDir -eq "") { $BuildDir = Join-Path $CoreRoot "build\bin\Release" }
$repoRoot = Split-Path -Parent $PSScriptRoot
if ($OutDir -eq "") { $OutDir = Join-Path $repoRoot "forge-studio\server-packages" }

foreach ($req in @(
    (Join-Path $BuildDir "worldserver.exe"),
    (Join-Path $BuildDir "authserver.exe"),
    (Join-Path $BuildDir "configs\worldserver.conf.dist"),
    (Join-Path $BuildDir "configs\authserver.conf.dist"),
    (Join-Path $CoreRoot "data\sql\base\db_world")
)) {
    if (-not (Test-Path $req)) { throw "missing required input: $req" }
}

$rev = ""
try { $rev = (git -C $CoreRoot rev-parse --short HEAD 2>$null) } catch {}
if ($null -eq $rev) { $rev = "" }
$rev = "$rev".Trim()
$stamp = Get-Date -Format "yyyyMMdd"
$revTag = if ($rev -ne "") { $rev } else { "local" }
$zipName = "forge-server-pack-$stamp-$revTag.zip"

# --- runtime DLLs ------------------------------------------------------------
# AzerothCore's cmake does not copy its dependencies next to the binaries, so
# on a machine where MySQL and OpenSSL live in Program Files the build tree has
# exes and nothing else - and those exes cannot start anywhere. Worse, they die
# with no output at all, because a missing import is resolved before main().
#
# The versions have to match what was LINKED, not whatever is installed on the
# machine that opens the package (a MySQL client of the wrong version gets as
# far as a "does not match the version id used to compile" fatal error). So ask
# the build itself: CMakeCache.txt records exactly which libraries were used.
function Get-CMakeCacheValue($cacheText, $name) {
    $m = [regex]::Match($cacheText, "(?m)^$([regex]::Escape($name)):[A-Z]+=(.+)$")
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return ""
}

function Resolve-RuntimeDlls($BuildDir) {
    $found = [ordered]@{}
    # A local build tree often already has them next to the exes; those win.
    Get-ChildItem $BuildDir -File -Filter "*.dll" -ErrorAction SilentlyContinue |
        ForEach-Object { $found[$_.Name] = $_.FullName }

    $cacheText = ""
    $dir = Get-Item $BuildDir
    for ($i = 0; $i -lt 6 -and $null -ne $dir; $i++) {
        $c = Join-Path $dir.FullName "CMakeCache.txt"
        if (Test-Path $c) { $cacheText = Get-Content $c -Raw; Write-Host "cmake cache: $c"; break }
        $dir = $dir.Parent
    }

    $add = {
        param($path)
        if ($path -and (Test-Path $path)) {
            $f = Get-Item $path
            if (-not $found.Contains($f.Name)) { $found[$f.Name] = $f.FullName }
        }
    }

    # MySQL: MYSQL_LIBRARY points at the import library; the DLL sits beside it
    # or one level over in bin\.
    $mysqlLib = Get-CMakeCacheValue $cacheText "MYSQL_LIBRARY"
    if ($mysqlLib) {
        $libDir = Split-Path -Parent $mysqlLib
        & $add (Join-Path $libDir "libmysql.dll")
        & $add (Join-Path (Split-Path -Parent $libDir) "bin\libmysql.dll")
    }

    # OpenSSL: the soname carries the major version (libssl-3-x64.dll today,
    # -4- on a newer install), so glob rather than hardcode - and take them
    # from the root this build compiled against.
    $sslRoots = @()
    $inc = Get-CMakeCacheValue $cacheText "OPENSSL_INCLUDE_DIR"
    if ($inc) { $sslRoots += (Split-Path -Parent $inc) }
    $root = Get-CMakeCacheValue $cacheText "OPENSSL_ROOT_DIR"
    if ($root) { $sslRoots += $root }
    if ($env:OPENSSL_ROOT_DIR) { $sslRoots += $env:OPENSSL_ROOT_DIR }
    foreach ($r in ($sslRoots | Where-Object { $_ } | Select-Object -Unique)) {
        foreach ($sub in @("bin", "lib")) {
            $d = Join-Path $r $sub
            if (-not (Test-Path $d)) { continue }
            # Only if the build tree did not already hand us a pair: the
            # installed OpenSSL can be a major version ahead of the one this
            # build linked, and shipping both would be two answers to one
            # question.
            if (-not ($found.Keys | Where-Object { $_ -like "libssl-*" })) {
                Get-ChildItem $d -File -Filter "lib*-x64.dll" -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -like "libssl-*" -or $_.Name -like "libcrypto-*" } |
                    ForEach-Object { & $add $_.FullName }
            }
            # The legacy provider is loaded at runtime, not imported, so a
            # missing one fails later and stranger than a missing import.
            & $add (Join-Path $d "legacy.dll")
            & $add (Join-Path $d "ossl-modules\legacy.dll")
        }
    }

    # The Visual C++ runtime the exes, libmysql and OpenSSL import (vcruntime140, vcruntime140_1, msvcp140). A
    # clean Windows has none of it, and every machine that builds or smoke-tests this has it installed, so nothing
    # here failed without it: found by Forge Studio's beta in Windows Sandbox (2026-11-27: authserver.exe,
    # worldserver.exe and map_extractor.exe exit 0xC0000135, STATUS_DLL_NOT_FOUND). Shipped app-local, from the
    # Visual Studio that built this (VC\Redist\MSVC\<version>\x64\Microsoft.VC14x.CRT, redistributable as is).
    $vswhere = Join-Path ${env:ProgramFiles(x86)} "Microsoft Visual Studio\Installer\vswhere.exe"
    $vsRoots = @()
    if (Test-Path $vswhere) { $vsRoots = @(& $vswhere -all -products * -property installationPath) }
    $crt = $vsRoots |
        ForEach-Object { Get-ChildItem (Join-Path $_ "VC\Redist\MSVC") -Directory -ErrorAction SilentlyContinue } |
        Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
        Sort-Object { [version]$_.Name } -Descending |
        ForEach-Object { Get-ChildItem (Join-Path $_.FullName "x64") -Directory -Filter "Microsoft.VC14*.CRT" -ErrorAction SilentlyContinue } |
        Select-Object -First 1
    if ($crt) {
        Write-Host "VC++ runtime from $($crt.FullName)"
        foreach ($n in @("vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll")) { & $add (Join-Path $crt.FullName $n) }
    }

    foreach ($must in @("libmysql.dll", "vcruntime140.dll", "vcruntime140_1.dll", "msvcp140.dll")) {
        if (-not $found.Contains($must)) {
            throw "cannot find $must for this build - the package would ship exes that cannot start. Looked next to $BuildDir and at the libraries CMakeCache.txt recorded."
        }
    }
    if (-not ($found.Keys | Where-Object { $_ -like "libssl-*" })) {
        throw "cannot find OpenSSL's libssl DLL for this build - see above."
    }
    return $found
}

$runtimeDlls = Resolve-RuntimeDlls $BuildDir
foreach ($k in $runtimeDlls.Keys) { Write-Host "runtime dll: $k <- $($runtimeDlls[$k])" }

$stage = Join-Path $env:TEMP ("fs-server-pack-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force $stage | Out-Null

try {
    Write-Host "staging to $stage"

    # --- binaries (root exes only; logs/data dirs stay out). The extractor
    # tools go under tools\ instead of the root - the wizard's "Extract from
    # client" pulls them from there. ---
    $toolExes = @("map_extractor.exe", "vmap4_extractor.exe", "vmap4_assembler.exe", "mmaps_generator.exe", "dbimport.exe")
    Get-ChildItem $BuildDir -File | Where-Object { $_.Extension -eq ".exe" -and $_.Name -notin $toolExes } |
        Copy-Item -Destination $stage
    foreach ($k in $runtimeDlls.Keys) { Copy-Item $runtimeDlls[$k] -Destination (Join-Path $stage $k) }

    # --- extractor tools (tools\) - optional but strongly recommended: without
    # them the package cannot extract dbc/maps/vmaps/mmaps from a client ---
    $toolsDst = Join-Path $stage "tools"
    $shipped = @()
    foreach ($t in @("map_extractor.exe", "vmap4_extractor.exe", "vmap4_assembler.exe", "mmaps_generator.exe")) {
        $src = Join-Path $BuildDir $t
        if (Test-Path $src) {
            if (-not (Test-Path $toolsDst)) { New-Item -ItemType Directory -Force $toolsDst | Out-Null }
            Copy-Item $src -Destination $toolsDst
            $shipped += $t
        }
    }
    if ($shipped.Count -gt 0) {
        # mmaps_generator refuses to run without its yaml config
        $yaml = Join-Path $CoreRoot "src\tools\mmaps_generator\mmaps-config.yaml"
        if (Test-Path $yaml) { Copy-Item $yaml -Destination $toolsDst }
        # the tools link against the same runtime DLLs as the servers
        foreach ($k in $runtimeDlls.Keys) { Copy-Item $runtimeDlls[$k] -Destination (Join-Path $toolsDst $k) }
        Write-Host "tools: $($shipped -join ', ')"
    } else {
        Write-Host "WARNING: no extractor tools in $BuildDir (build the core with -DTOOLS_BUILD=maps-only) - packaging without tools\"
    }

    # --- config templates (.dist only - live .conf may hold passwords) ---
    $cfgDst = Join-Path $stage "configs"
    New-Item -ItemType Directory -Force $cfgDst | Out-Null
    Get-ChildItem (Join-Path $BuildDir "configs") -File -Filter "*.dist" |
        Copy-Item -Destination $cfgDst
    $modSrc = Join-Path $BuildDir "configs\modules"
    if (Test-Path $modSrc) {
        $modDst = Join-Path $cfgDst "modules"
        New-Item -ItemType Directory -Force $modDst | Out-Null
        Get-ChildItem $modSrc -File -Filter "*.dist" | Copy-Item -Destination $modDst
    }

    # --- Eluna runtime extensions (user lua_scripts are private - not shipped) ---
    $extSrc = Join-Path $BuildDir "lua_scripts\extensions"
    if (Test-Path $extSrc) {
        Copy-Item $extSrc -Destination (Join-Path $stage "lua_scripts\extensions") -Recurse
    } else {
        New-Item -ItemType Directory -Force (Join-Path $stage "lua_scripts") | Out-Null
    }

    # --- SQL tree for the DBUpdater (SourceDirectory = <install>\source) ---
    foreach ($sub in @("base", "updates", "custom")) {
        $src = Join-Path $CoreRoot "data\sql\$sub"
        if (Test-Path $src) {
            Copy-Item $src -Destination (Join-Path $stage "source\data\sql\$sub") -Recurse
        }
    }

    # --- module SQL. A module's tables do NOT live in data\sql: UpdateFetcher
    # looks them up at <SourceDirectory>\modules\<folder>\data\sql\db-*, where
    # <folder> is the module's directory name (that is what cmake bakes into
    # AC_MODULES_LIST). Ship a module without this and it compiles in fine and
    # then fails at runtime on tables that were never created. ---
    $modules = @()
    $modRoot = Join-Path $CoreRoot "modules"
    if (Test-Path $modRoot) {
        foreach ($dir in (Get-ChildItem $modRoot -Directory | Sort-Object Name)) {
            $confs = @()
            $confDir = Join-Path $dir.FullName "conf"
            if (Test-Path $confDir) {
                # Same glob cmake uses — a module's conf.sh.dist is not a config.
                $confs = @(Get-ChildItem $confDir -File -Filter "*.conf.dist" |
                    ForEach-Object { $_.Name -replace '\.conf\.dist$', '' })
            }
            $sqlSrc = Join-Path $dir.FullName "data\sql"
            $hasSql = Test-Path $sqlSrc
            if ($hasSql) {
                $sqlDst = Join-Path $stage "source\modules\$($dir.Name)\data\sql"
                New-Item -ItemType Directory -Force (Split-Path -Parent $sqlDst) | Out-Null
                Copy-Item $sqlSrc -Destination $sqlDst -Recurse
            }
            $rev = ""
            try { $rev = "$(git -C $dir.FullName rev-parse HEAD 2>$null)".Trim() } catch {}
            $modules += [ordered]@{
                folder  = $dir.Name
                configs = $confs
                rev     = $rev
                hasSql  = [bool]$hasSql
            }
            Write-Host ("module: {0} (configs: {1}; sql: {2})" -f $dir.Name,
                $(if ($confs.Count) { $confs -join ', ' } else { 'none' }),
                $(if ($hasSql) { 'yes' } else { 'none' }))
        }
    }

    # --- manifest ---
    $manifest = [ordered]@{
        format  = 1
        kind    = "forge-server-package"
        name    = $Name
        coreRev = $revTag
        built   = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
        # What went in, with each module pinned to the revision it was built
        # from — this is what the module catalog is checked against.
        modules = $modules
    }
    $manifestPath = Join-Path $stage "manifest.json"
    # -Depth: the default of 2 flattens modules[].configs into type names.
    [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding $false))

    # --- zip (System.IO.Compression - Compress-Archive chokes on 1800 files).
    # Entry names are forced to forward slashes: .NET Framework's
    # CreateFromDirectory writes backslash entry names, which the Rust zip
    # reader (and any non-Windows unzip) treats as literal characters. ---
    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $zipPath = Join-Path $OutDir $zipName
    if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::Open($zipPath, "Create")
    try {
        $stageFull = (Get-Item $stage).FullName
        Get-ChildItem $stage -Recurse -File | ForEach-Object {
            $rel = $_.FullName.Substring($stageFull.Length + 1).Replace("\", "/")
            [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip, $_.FullName, $rel, [System.IO.Compression.CompressionLevel]::Optimal)
        }
    } finally {
        $zip.Dispose()
    }

    $files = (Get-ChildItem $stage -Recurse -File | Measure-Object).Count
    $mb = [math]::Round((Get-Item $zipPath).Length / 1MB, 1)
    Write-Host "package: $zipPath"
    Write-Host "         $files files, $mb MB, core rev $revTag"
} finally {
    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
}
