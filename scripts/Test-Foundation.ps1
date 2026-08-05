[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
$terraformRoots = @(
    'infra',
    'infra/modules/fabric_environment',
    'infra/environments/dev',
    'infra/environments/prod'
)

function Invoke-CheckedCommand {
    param(
        [Parameter(Mandatory)]
        [string]$Executable,

        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Executable $($Arguments -join ' ') failed with exit code $LASTEXITCODE."
    }
}

if (-not (Get-Command terraform -ErrorAction SilentlyContinue)) {
    throw 'Terraform is required but was not found on PATH.'
}

Push-Location $repoRoot
try {
    & "$PSScriptRoot/Test-PublicRepoSafety.ps1" -IncludeHistory

    foreach ($jsonTemplate in Get-ChildItem (Join-Path $repoRoot 'deployment') -Filter '*.example.json') {
        Get-Content -LiteralPath $jsonTemplate.FullName -Raw | ConvertFrom-Json -Depth 20 | Out-Null
    }

    foreach ($scriptPath in @(
            (Join-Path $PSScriptRoot 'Deploy-FabricFoundation.ps1'),
            (Join-Path $PSScriptRoot 'Destroy-FabricFoundation.ps1'),
            (Join-Path $PSScriptRoot 'Test-DeploymentWrapper.ps1'),
            (Join-Path $PSScriptRoot 'Test-TeardownWrapper.ps1')
        )) {
        $tokens = $null
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors) | Out-Null
        if ($parseErrors.Count -gt 0) {
            throw "PowerShell parser errors found in $scriptPath."
        }
    }

    & "$PSScriptRoot/Test-DeploymentWrapper.ps1"
    & "$PSScriptRoot/Test-TeardownWrapper.ps1"

    Invoke-CheckedCommand -Executable 'terraform' -Arguments @('fmt', '-check', '-recursive', 'infra')

    $teardownOverridePath = Join-Path $repoRoot 'infra/teardown_override.tf'
    Copy-Item -LiteralPath (Join-Path $repoRoot 'infra/teardown_override.tf.example') -Destination $teardownOverridePath
    try {
        Invoke-CheckedCommand -Executable 'terraform' -Arguments @('-chdir=infra', 'init', '-backend=false', '-lockfile=readonly', '-input=false')
        Invoke-CheckedCommand -Executable 'terraform' -Arguments @('-chdir=infra', 'validate')
    }
    finally {
        Remove-Item -LiteralPath $teardownOverridePath -Force -ErrorAction SilentlyContinue
    }

    foreach ($terraformRoot in $terraformRoots) {
        Write-Output "Validating $terraformRoot"
        Invoke-CheckedCommand -Executable 'terraform' -Arguments @("-chdir=$terraformRoot", 'init', '-backend=false', '-lockfile=readonly', '-input=false')
        Invoke-CheckedCommand -Executable 'terraform' -Arguments @("-chdir=$terraformRoot", 'validate')
    }

    Write-Output 'Foundation validation passed.'
}
finally {
    Pop-Location
}