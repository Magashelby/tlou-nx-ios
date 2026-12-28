param(
    [Parameter(Position = 0)][string]$Game,
    [Parameter(Position = 1)][string]$Result
)

$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Image = 'tlou-nx-build'
$Work = 'tlou-nx-work'
$Checker = 'python:3.12-alpine'

function Stop-Prep([string[]]$Lines) {
    Write-Host ''
    $Lines | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    exit 1
}

function Test-Image([string]$Name) {
    docker image inspect $Name 2>$null | Out-Null
    $LASTEXITCODE -eq 0
}

if (-not $Game) {
    Write-Host @'
Prepares The Last of Us Remastered (PS4 CUSA00557 v1.11) on Windows for iPhone (tlou-ios):
  1. Verifies your decrypted PS4 game folder (CUSA00557 + update 1.11)
  2. Translates eboot.bin -> out\ios-generated.tar.gz (for cloud macOS IPA build)
  3. Packs game archives/sounds/movies -> out\ios-game\ (copy this to iPhone Files -> tlou-ios -> game\)

Usage:
  powershell -ExecutionPolicy Bypass -File tools\ios\recomp_on_windows.ps1 "D:\CUSA00557" ["E:\output"]
'@
    exit 2
}

$Game = $Game.Trim('"')
if (-not (Test-Path -LiteralPath $Game -PathType Container)) {
    Stop-Prep "Folder not found: $Game", 'Pass the full path to your decrypted PS4 CUSA00557 v1.11 folder.'
}
$Game = (Get-Item -LiteralPath $Game).FullName

if (-not $Result) { $Result = Join-Path $Root 'out' }
$Result = [IO.Directory]::CreateDirectory($Result.Trim('"')).FullName

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
    Stop-Prep 'Docker Desktop is not installed.', 'Install Docker Desktop for Windows and start it first.'
}
$system = docker version -f '{{.Server.Os}}' 2>$null
if ($LASTEXITCODE -ne 0 -or $system -ne 'linux') {
    Stop-Prep 'Docker Desktop must be running in Linux containers mode.'
}

$folders = '--mount', "type=bind,source=$Root,target=/src,readonly",
           '--mount', "type=bind,source=$Result,target=/out",
           '--mount', "type=volume,source=$Work,target=/work",
           '--mount', "type=bind,source=$Game,target=/data,readonly"

if (-not (Test-Image $Checker)) {
    docker pull -q $Checker | Out-Null
}
Write-Host 'Checking PS4 game files (CUSA00557 v1.11)...'
docker run --rm @folders -e PYTHONDONTWRITEBYTECODE=1 $Checker python3 /src/tools/docker/game_folder.py files /data
if ($LASTEXITCODE -ne 0) {
    Stop-Prep 'Game folder check failed. Make sure CUSA00557 + update 1.11 are decrypted and merged in one folder.'
}

if (-not (Test-Image $Image)) {
    Write-Host 'Building Docker toolchain image (one time)...'
    docker build -t $Image (Join-Path $Root 'tools/docker')
    if ($LASTEXITCODE -ne 0) { Stop-Prep 'Docker image build failed.' }
}

Write-Host 'Translating eboot.bin and packing game data for iOS...'
$window = @()
if (-not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected) { $window = @('-it') }
docker run --rm --init @window @folders -e JOBS -e KEEP_FULL_MIPS -e KEEP_SPEECH -e MOVIE_RES -e MOVIE_FPS `
    -e MOVIE_SKIP -e MOVIE_ENCODER $Image ios-prep
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host ''
Write-Host 'Done! Next steps for iPhone 15 Pro:' -ForegroundColor Green
Write-Host "  1. Packed game files (~23 GB): $(Join-Path $Result 'ios-game')"
Write-Host '     Copy its contents into iPhone: Files -> On My iPhone -> tlou-ios -> game\'
Write-Host "  2. Generated C code archive:   $(Join-Path $Result 'ios-generated.tar.gz')"
Write-Host '     Build the .ipa in a PRIVATE GitHub Actions run (see docs/ios.md). Never share it publicly!'
