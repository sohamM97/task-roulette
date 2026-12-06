param(
    [ValidateSet('windows', 'chrome', 'linux')]
    [string]$Device = 'windows'
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) {
    throw 'Flutter was not found on PATH. Install Flutter and reopen PowerShell.'
}

$defines = @{}
$googleServicesPath = Join-Path $PSScriptRoot 'android/app/google-services.json'
if (Test-Path $googleServicesPath) {
    $googleServices = Get-Content $googleServicesPath -Raw | ConvertFrom-Json
    if ($googleServices.project_info.project_id) {
        $defines['FIREBASE_PROJECT_ID'] = $googleServices.project_info.project_id
    }
    if ($googleServices.client[0].api_key[0].current_key) {
        $defines['FIREBASE_API_KEY'] = $googleServices.client[0].api_key[0].current_key
    }
}

$envPath = Join-Path $PSScriptRoot '.env'
if (Test-Path $envPath) {
    foreach ($line in Get-Content $envPath) {
        if ($line -match '^\s*(#.*)?$') { continue }
        if ($line -match '^\s*([^=\s]+)\s*=\s*(.*?)\s*$') {
            $defines[$Matches[1]] = $Matches[2]
        }
    }
}

$flutterArgs = @('run', '-d', $Device)
foreach ($entry in $defines.GetEnumerator()) {
    $flutterArgs += "--dart-define=$($entry.Key)=$($entry.Value)"
}

Push-Location $PSScriptRoot
try {
    & flutter @flutterArgs
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
finally {
    Pop-Location
}
