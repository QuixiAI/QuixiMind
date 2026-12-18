# QuixiMind Installer (Windows PowerShell)
# Usage:
#   irm https://raw.githubusercontent.com/QuixiAI/QuixiMind/main/install.ps1 | iex
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/QuixiAI/QuixiMind/main/install.ps1))) -Docker -Port 5439

param(
    [switch]$Docker,
    [string]$Archive,
    [int]$Port = 5439,
    [string]$Version = "latest",
    [string]$Repo = "QuixiAI/QuixiMind",
    [string]$Image = "ghcr.io/quixiai/quiximind:latest"
)

$ErrorActionPreference = "Stop"

$InstallDir = Join-Path $env:LOCALAPPDATA "Programs\QuixiMind\bin"
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

$Asset = "qm-x86_64-pc-windows-msvc.zip"
$BaseUrl = if ($Version -eq "latest") {
    "https://github.com/$Repo/releases/latest/download"
} else {
    "https://github.com/$Repo/releases/download/$Version"
}

$TmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("quiximind-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null

try {
    $ZipPath = Join-Path $TmpDir $Asset
    $SumsPath = Join-Path $TmpDir "SHA256SUMS.txt"

    if ($Archive) {
        $ZipPath = (Resolve-Path -LiteralPath $Archive).Path
        $Asset = Split-Path -Leaf $ZipPath
        $SumsPath = Join-Path (Split-Path -Parent $ZipPath) "SHA256SUMS.txt"
    } else {
        Write-Host "Downloading $Asset from $Repo ($Version)..."
        Invoke-WebRequest -Uri "$BaseUrl/$Asset" -OutFile $ZipPath -UseBasicParsing
        Invoke-WebRequest -Uri "$BaseUrl/SHA256SUMS.txt" -OutFile $SumsPath -UseBasicParsing
    }

    $ExpectedLine = Select-String -LiteralPath $SumsPath -Pattern ("\s" + [regex]::Escape($Asset) + '$') | Select-Object -First 1
    if (-not $ExpectedLine) { throw "Checksum entry not found for $Asset" }
    $ExpectedHash = ($ExpectedLine.Line -split "\s+")[0].ToLower()
    $ActualHash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLower()
    if ($ExpectedHash -ne $ActualHash) { throw "SHA-256 mismatch for $Asset" }

    Expand-Archive -Path $ZipPath -DestinationPath $TmpDir -Force
    if (-not (Test-Path (Join-Path $TmpDir "quiximind\embeddinggemma.exe"))) { throw "Incomplete package" }
    & (Join-Path $TmpDir "qm.exe") setup
    if ($LASTEXITCODE -ne 0) { throw "QuixiMind setup failed" }
    Copy-Item (Join-Path $TmpDir "quiximind") -Destination $InstallDir -Recurse -Force
    Copy-Item (Join-Path $TmpDir "qm.exe") (Join-Path $InstallDir "qm.exe") -Force
    $env:Path = "$InstallDir;$env:Path"
    Write-Host "Installed qm.exe to $InstallDir (SHA-256 verified). Start MCP with qm mcp."

    if (Test-Path (Join-Path $InstallDir "quiximind\qm-ui.exe")) { Write-Host "Open desktop chat with qm ui." }

    $UserPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if ($UserPath -notlike "*$InstallDir*") {
        [Environment]::SetEnvironmentVariable("Path", "$UserPath;$InstallDir", "User")
        Write-Host "Added $InstallDir to user PATH. Open a new terminal to use 'qm'."
    }
} finally {
    Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
}

if ($Docker) {
    Write-Host "Starting $Image on 127.0.0.1:${Port} -> 5432..."
    docker run -d --name quiximind --restart unless-stopped `
        -e "POSTGRES_PASSWORD=quiximind" `
        -p "127.0.0.1:${Port}:5432" `
        -v quiximind_data:/var/lib/postgresql/data `
        $Image | Out-Null

    if ($LASTEXITCODE -ne 0) { throw "Docker failed to start QuixiMind" }
    for ($i = 0; $i -lt 30; $i++) {
        docker exec quiximind pg_isready -h 127.0.0.1 -U quiximind -d quiximind | Out-Null
        if ($LASTEXITCODE -eq 0) { break }
        Start-Sleep -Seconds 1
    }
    if ($LASTEXITCODE -ne 0) { throw "PostgreSQL failed to become ready" }
    & (Join-Path $InstallDir "qm.exe") --database-url "postgres://quiximind_app:quiximind_app@127.0.0.1:${Port}/quiximind" doctor | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "QuixiMind database check failed" }
    Write-Host "QuixiMind is running!"
    Write-Host "  DATABASE_URL=postgres://quiximind_app:quiximind_app@127.0.0.1:${Port}/quiximind"
}
