# =============================================================================
# Route Tracker - One-shot deployment
# =============================================================================
# Automates the full deployment pipeline:
#   1. Generate the idempotent EF Core migration script
#   2. Package the backend (dotnet publish) and frontend (vite build)
#   3. Upload everything to the server via scp
#   4. Run the server-side script (migration + install + restart)
#
# Prerequisites (on this Windows machine):
#   - .NET SDK + dotnet-ef tool
#   - Node.js / npm
#   - OpenSSH client (ssh, scp) with key-based access to the server
#
# Usage:
#   .\scripts\website\deploy\deploy.ps1
#   .\scripts\website\deploy\deploy.ps1 -SkipFrontend          # backend + migration only
#   .\scripts\website\deploy\deploy.ps1 -NoServerDeploy        # build + upload, run server step manually
#   .\scripts\website\deploy\deploy.ps1 -SshHost user@host -BackendUrl https://example.com
# =============================================================================

[CmdletBinding()]
param(
    [string]$SshHost       = "sully@sulli.tech",
    [string]$BackendUrl    = "https://er-route-tracker.sulli.tech",
    [string]$RemoteStaging = "/tmp/rt-deploy",
    [switch]$SkipBackend,
    [switch]$SkipFrontend,
    [switch]$SkipMigration,
    [switch]$NoServerDeploy
)

$ErrorActionPreference = "Stop"

function Fail($msg) { Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }
function Step($msg) { Write-Host ""; Write-Host "==> $msg" -ForegroundColor Cyan }

# --- Resolve paths -----------------------------------------------------------
$ScriptDir    = Split-Path -Parent $MyInvocation.MyCommand.Path
$ProjectRoot  = (Resolve-Path (Join-Path $ScriptDir "..\..\..")).Path
$BackendPath  = Join-Path $ProjectRoot "website\backend"
$FrontendPath = Join-Path $ProjectRoot "website\frontend"
$ServerScript = Join-Path $ScriptDir "server-deploy.sh"

if (-not (Test-Path (Join-Path $BackendPath "RouteTracker.csproj"))) { Fail "Backend project not found at $BackendPath" }
if (-not (Test-Path $ServerScript)) { Fail "server-deploy.sh not found at $ServerScript" }

# --- Local staging folder ----------------------------------------------------
$Stage = Join-Path $ProjectRoot "packages\deploy"
if (Test-Path $Stage) { Remove-Item $Stage -Recurse -Force }
New-Item -ItemType Directory -Path $Stage -Force | Out-Null

Write-Host "=================================================="
Write-Host "  Route Tracker - Deployment"                     -ForegroundColor Cyan
Write-Host "=================================================="
Write-Host "  Server      : $SshHost"
Write-Host "  Backend URL : $BackendUrl"
Write-Host "  Staging     : $RemoteStaging (remote)"
Write-Host ""

# --- 1) Idempotent migration script -----------------------------------------
if (-not $SkipMigration) {
    Step "Generating idempotent migration script..."
    Push-Location $BackendPath
    try {
        dotnet ef migrations script --idempotent --output (Join-Path $Stage "migrations.sql")
        if ($LASTEXITCODE -ne 0) { Fail "dotnet ef migrations script failed" }
    } finally { Pop-Location }
}

# --- 2) Backend publish + zip ------------------------------------------------
if (-not $SkipBackend) {
    Step "Publishing backend (Release)..."
    $Publish = Join-Path $Stage "backend_publish"
    Push-Location $BackendPath
    try {
        dotnet publish -c Release -o $Publish --verbosity quiet
        if ($LASTEXITCODE -ne 0) { Fail "backend publish failed" }
    } finally { Pop-Location }
    Compress-Archive -Path (Join-Path $Publish "*") -DestinationPath (Join-Path $Stage "backend.zip") -Force
    Remove-Item $Publish -Recurse -Force
    Write-Host "   backend.zip ready ($([math]::Round((Get-Item (Join-Path $Stage 'backend.zip')).Length/1MB,2)) MB)"
}

# --- 3) Frontend build + zip -------------------------------------------------
if (-not $SkipFrontend) {
    Step "Building frontend (VITE_BACKEND_URL=$BackendUrl)..."
    Push-Location $FrontendPath
    try {
        if (-not (Test-Path "node_modules")) {
            Write-Host "   Installing npm dependencies..."
            npm install
            if ($LASTEXITCODE -ne 0) { Fail "npm install failed" }
        }
        $env:VITE_BACKEND_URL = $BackendUrl
        npm run build
        if ($LASTEXITCODE -ne 0) { Fail "frontend build failed" }
        $Dist = Join-Path $FrontendPath "dist"
        if (-not (Test-Path $Dist)) { Fail "dist folder not found after build" }
        Compress-Archive -Path (Join-Path $Dist "*") -DestinationPath (Join-Path $Stage "frontend.zip") -Force
    } finally { Pop-Location }
    Write-Host "   frontend.zip ready ($([math]::Round((Get-Item (Join-Path $Stage 'frontend.zip')).Length/1MB,2)) MB)"
}

# Always include the server script so the remote always runs the repo version.
Copy-Item $ServerScript (Join-Path $Stage "server-deploy.sh") -Force

# --- 4) Upload ---------------------------------------------------------------
Step "Preparing remote staging and uploading..."
ssh $SshHost "rm -rf '$RemoteStaging' && mkdir -p '$RemoteStaging'"
if ($LASTEXITCODE -ne 0) { Fail "failed to prepare remote staging directory" }

Get-ChildItem $Stage -File | ForEach-Object {
    Write-Host "   scp $($_.Name)"
    scp $_.FullName "${SshHost}:$RemoteStaging/"
    if ($LASTEXITCODE -ne 0) { Fail "scp failed for $($_.Name)" }
}

# --- 5) Run server-side deploy -----------------------------------------------
if (-not $NoServerDeploy) {
    Step "Running server-side deploy (sudo password may be prompted)..."
    # Strip CR (in case the .sh was checked out with CRLF) then run as root.
    ssh -t $SshHost "sed -i 's/\r$//' '$RemoteStaging/server-deploy.sh' && sudo bash '$RemoteStaging/server-deploy.sh' '$RemoteStaging'"
    if ($LASTEXITCODE -ne 0) { Fail "server-side deployment failed" }
} else {
    Step "Skipping server-side deploy (-NoServerDeploy)."
    Write-Host "   Run manually on the server:" -ForegroundColor Yellow
    Write-Host "   sudo bash '$RemoteStaging/server-deploy.sh' '$RemoteStaging'"
}

Write-Host ""
Write-Host "==> Done." -ForegroundColor Green
