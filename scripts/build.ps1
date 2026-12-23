# build.ps1 — generate + build the native projects (and optionally the server).
#
#   pwsh scripts/build.ps1            # build everything (Release x64) + server
#   pwsh scripts/build.ps1 -Core      # just core.dll
#   pwsh scripts/build.ps1 -NoServer  # native only
param(
    [switch]$Core,
    [switch]$NoServer,
    [string]$Config = "Release"
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$premake = (Get-Command premake5 -ErrorAction SilentlyContinue)?.Source
if (-not $premake) { $premake = "$env:USERPROFILE\.local\bin\premake5.exe" }
if (-not (Test-Path $premake)) { throw "premake5 not found on PATH" }

# Locate the newest VS 2022/2026 edition (Community/Professional/Enterprise/BuildTools) with the C++ tools.
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vsPath = if (Test-Path $vswhere) {
    & $vswhere -latest -products * -version "[17.0,19.0)" `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
}
$vcvars = if ($vsPath) { Join-Path $vsPath "VC\Auxiliary\Build\vcvars64.bat" }
if (-not $vcvars -or -not (Test-Path $vcvars)) { throw "vcvars64.bat not found — install the Visual Studio C++ tools" }

$isVs2026 = $vsPath -like "*\18\*"
& $premake ($isVs2026 ? "vs2026" : "vs2022") | Out-Null

$solution = $isVs2026 ? "gmod-mcp.slnx" : "gmod-mcp.sln"
$target = if ($Core) { "core.vcxproj" } else { $solution }
cmd /c "`"$vcvars`" >nul 2>&1 && cd /d `"$root\build`" && msbuild $target /p:Configuration=$Config /p:Platform=x64 /m /v:minimal /nologo"
if ($LASTEXITCODE -ne 0) { throw "native build failed" }

if (-not $NoServer -and -not $Core) {
    Push-Location "$root\server"
    npm install | Out-Null
    npm run build
    Pop-Location
}

Write-Host "`nBuilt -> $root\build\bin\$Config" -ForegroundColor Green
