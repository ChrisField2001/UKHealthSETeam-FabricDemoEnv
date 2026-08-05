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

    Invoke-CheckedCommand -Executable 'terraform' -Arguments @('fmt', '-check', '-recursive', 'infra')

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