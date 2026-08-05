[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$deploymentScript = Join-Path $PSScriptRoot 'Deploy-FabricFoundation.ps1'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "fabric-wrapper-test-$([guid]::NewGuid().ToString('N'))"
$mockBin = Join-Path $tempRoot 'bin'
$bootstrapVariablesPath = Join-Path $tempRoot 'bootstrap.json'
$variablesPath = Join-Path $tempRoot 'dev.json'
$prodVariablesPath = Join-Path $tempRoot 'prod.json'
$varFileRecord = Join-Path $tempRoot 'var-file.txt'
$planFileRecord = Join-Path $tempRoot 'plan-file.txt'
$azCommandRecord = Join-Path $tempRoot 'az-commands.txt'
$fabricLoginMarker = Join-Path $tempRoot 'fabric-login.txt'
$remoteStatePath = Join-Path $tempRoot 'remote-bootstrap.tfstate'
$mockSubscriptionId = [guid]::NewGuid().ToString()
$mockTenantId = [guid]::NewGuid().ToString()
$mockUserName = "test-operator-$([guid]::NewGuid().ToString('N'))"

$authenticationVariablePattern = '^(?:ARM_|FABRIC_|AZURE_(?:ACCESS|CLIENT|TENANT|SUBSCRIPTION|FEDERATED_TOKEN)|ACTIONS_ID_TOKEN|SYSTEM_ACCESS|SYSTEM_OIDC)'
$conflictingVariables = @(Get-ChildItem Env: | Where-Object { $_.Name -match $authenticationVariablePattern } | Select-Object -ExpandProperty Name)
$originalEnvironment = @{}

New-Item -ItemType Directory -Path $mockBin -Force | Out-Null

$terraformMock = @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)

if ($Arguments -contains 'state' -and $Arguments -contains 'pull' -and -not [string]::IsNullOrWhiteSpace($env:MOCK_REMOTE_STATE_PATH)) {
    Get-Content -LiteralPath $env:MOCK_REMOTE_STATE_PATH -Raw
}
elseif ($Arguments -contains 'plan') {
    $varArgument = $Arguments | Where-Object { $_ -like '-var-file=*' } | Select-Object -First 1
    $planArgument = $Arguments | Where-Object { $_ -like '-out=*' } | Select-Object -First 1
    if (-not $varArgument -or -not $planArgument) {
        throw 'Mock plan requires explicit var-file and out arguments.'
    }

    $varPath = $varArgument.Substring('-var-file='.Length)
    $planPath = $planArgument.Substring('-out='.Length)
    $rawVariables = Get-Content -LiteralPath $varPath -Raw
    if ($rawVariables -match '"capacity_sku"') {
        if ($rawVariables -notmatch '"additional_capacity_administrators"\s*:\s*\[') {
            throw 'additional_capacity_administrators was not serialized as an array.'
        }
        if ($rawVariables -notmatch '"workspace_role_assignments"\s*:\s*\{') {
            throw 'workspace_role_assignments was not serialized as an object.'
        }
    }

    Set-Content -LiteralPath $env:MOCK_VAR_FILE_RECORD -Value $varPath -Encoding utf8NoBOM
    Set-Content -LiteralPath $env:MOCK_PLAN_FILE_RECORD -Value $planPath -Encoding utf8NoBOM
    Set-Content -LiteralPath $planPath -Value 'mock plan' -Encoding utf8NoBOM
}
exit 0
'@

$azMock = @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)

if (-not [string]::IsNullOrWhiteSpace($env:MOCK_AZ_COMMAND_RECORD)) {
    Add-Content -LiteralPath $env:MOCK_AZ_COMMAND_RECORD -Value ($Arguments -join ' ') -Encoding utf8NoBOM
}

if ($Arguments.Count -ge 2 -and $Arguments[0] -eq 'account' -and $Arguments[1] -eq 'show') {
    [ordered]@{
        id       = $env:MOCK_SUBSCRIPTION_ID
        name     = 'test-subscription'
        tenantId = $env:MOCK_TENANT_ID
        user     = [ordered]@{ name = $env:MOCK_USER_NAME; type = 'user' }
    } | ConvertTo-Json -Compress
}
elseif ($Arguments.Count -ge 2 -and $Arguments[0] -eq 'provider' -and $Arguments[1] -eq 'show') {
    Write-Output 'Registered'
}
elseif ($Arguments.Count -ge 2 -and $Arguments[0] -eq 'account' -and $Arguments[1] -eq 'get-access-token') {
    if ($env:MOCK_FABRIC_TOKEN_FAILURE -eq 'true') {
        exit 1
    }
    if ($env:MOCK_FABRIC_TOKEN_REQUIRES_LOGIN -eq 'true' -and -not (Test-Path -LiteralPath $env:MOCK_FABRIC_LOGIN_MARKER)) {
        exit 1
    }
    Write-Output '2099-01-01 00:00:00.000000'
}
elseif ($Arguments.Count -ge 1 -and $Arguments[0] -eq 'login') {
    Set-Content -LiteralPath $env:MOCK_FABRIC_LOGIN_MARKER -Value 'completed' -Encoding utf8NoBOM
}
elseif ($Arguments.Count -ge 3 -and $Arguments[0] -eq 'storage' -and $Arguments[1] -eq 'blob' -and $Arguments[2] -eq 'upload') {
    if ($env:MOCK_REMOTE_STATE_EXISTS -eq 'true') {
        exit 1
    }
    $fileIndex = [array]::IndexOf($Arguments, '--file')
    if ($fileIndex -lt 0 -or $fileIndex + 1 -ge $Arguments.Count) {
        throw 'Mock Blob upload requires a file argument.'
    }
    Copy-Item -LiteralPath $Arguments[$fileIndex + 1] -Destination $env:MOCK_REMOTE_STATE_PATH -Force
}
exit 0
'@

Set-Content -LiteralPath (Join-Path $mockBin 'terraform-mock.ps1') -Value $terraformMock -Encoding utf8NoBOM
Set-Content -LiteralPath (Join-Path $mockBin 'az-mock.ps1') -Value $azMock -Encoding utf8NoBOM
$terraformMockPath = Join-Path $mockBin 'terraform-mock.ps1'
$azMockPath = Join-Path $mockBin 'az-mock.ps1'

$configuration = @{
    schemaVersion                    = 1
    subscription                     = 'test-subscription'
    resourceSuffix                   = 'demo01'
    owner                            = 'platform-team'
    costCenter                       = 'demo'
    capacitySku                      = 'F2'
    fabricLoginScope                 = 'api://fabric-terraform-provider/.default'
    additionalCapacityAdministrators = @()
    workspaceGroups                  = @{
        admin       = [guid]::NewGuid().ToString()
        contributor = ''
        viewer      = ''
    }
    stateBackend                    = @{
        resourceGroupName  = 'test-platform-rg'
        storageAccountName = 'teststateaccount'
        containerName       = 'tfstate'
        key                 = 'dev.tfstate'
    }
}
$configuration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $variablesPath -Encoding utf8NoBOM

$bootstrapConfiguration = @{
    schemaVersion     = 1
    subscription      = 'test-subscription'
    location          = 'uksouth'
    resourceSuffix    = 'demo01'
    owner             = 'platform-team'
    costCenter        = 'demo'
    githubRepository  = 'owner/repository'
    budgets           = @{
        devAmount     = 0
        prodAmount    = 0
        startDate     = $null
        contactEmails = @()
    }
    enableDeleteLocks = $true
    stateBackend      = @{
        resourceGroupName  = ''
        storageAccountName = ''
        containerName       = 'tfstate'
        key                 = 'bootstrap.tfstate'
    }
}
$bootstrapConfiguration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $bootstrapVariablesPath -Encoding utf8NoBOM

$prodConfiguration = $configuration | ConvertTo-Json -Depth 20 | ConvertFrom-Json -Depth 20
$prodConfiguration.stateBackend.key = 'prod.tfstate'
$prodConfiguration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $prodVariablesPath -Encoding utf8NoBOM

$env:MOCK_VAR_FILE_RECORD = $varFileRecord
$env:MOCK_PLAN_FILE_RECORD = $planFileRecord
$env:MOCK_AZ_COMMAND_RECORD = $azCommandRecord
$env:MOCK_REMOTE_STATE_EXISTS = 'false'
$env:MOCK_FABRIC_LOGIN_MARKER = $fabricLoginMarker
$env:MOCK_SUBSCRIPTION_ID = $mockSubscriptionId
$env:MOCK_TENANT_ID = $mockTenantId
$env:MOCK_USER_NAME = $mockUserName
$env:MOCK_REMOTE_STATE_PATH = $remoteStatePath
foreach ($name in $conflictingVariables) {
    $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    [Environment]::SetEnvironmentVariable($name, $null, 'Process')
}

try {
    & $deploymentScript -Stage bootstrap -VariablesFile $bootstrapVariablesPath -NonInteractive -ValidateVariablesOnly
    & $deploymentScript -Stage dev -VariablesFile $variablesPath -NonInteractive -ValidateVariablesOnly
    & $deploymentScript -Stage prod -VariablesFile $prodVariablesPath -NonInteractive -ValidateVariablesOnly

    $wrongKeyConfiguration = $prodConfiguration | ConvertTo-Json -Depth 20 | ConvertFrom-Json -Depth 20
    $wrongKeyConfiguration.stateBackend.key = 'dev.tfstate'
    $wrongKeyPath = Join-Path $tempRoot 'wrong-key.json'
    $wrongKeyConfiguration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $wrongKeyPath -Encoding utf8NoBOM
    $wrongKeyRejected = $false
    try {
        & $deploymentScript -Stage prod -VariablesFile $wrongKeyPath -NonInteractive -ValidateVariablesOnly
    }
    catch {
        $wrongKeyRejected = $_.Exception.Message -match 'stateBackend.key must be prod.tfstate'
    }
    if (-not $wrongKeyRejected) {
        throw 'Production variables accepted the development state key.'
    }

    $credentialConfiguration = $bootstrapConfiguration | ConvertTo-Json -Depth 20 | ConvertFrom-Json -Depth 20
    $credentialConfiguration | Add-Member -NotePropertyName client_secret -NotePropertyValue 'not-a-real-secret'
    $credentialPath = Join-Path $tempRoot 'credential-field.json'
    $credentialConfiguration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $credentialPath -Encoding utf8NoBOM
    $credentialRejected = $false
    try {
        & $deploymentScript -Stage bootstrap -VariablesFile $credentialPath -NonInteractive -ValidateVariablesOnly
    }
    catch {
        $credentialRejected = $_.Exception.Message -match 'Unexpected properties|Credential field'
    }
    if (-not $credentialRejected) {
        throw 'Credential-shaped deployment property was not rejected.'
    }

    Push-Location $tempRoot
    try {
        & $deploymentScript -Stage dev -VariablesFile $variablesPath -PlanOnly -NonInteractive `
            -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    finally {
        Pop-Location
    }

    $transientVariablesPath = (Get-Content -LiteralPath $varFileRecord -Raw).Trim()
    $transientPlanPath = (Get-Content -LiteralPath $planFileRecord -Raw).Trim()
    if (Test-Path -LiteralPath $transientVariablesPath) {
        throw 'Transient Terraform variables file was not removed.'
    }
    if (Test-Path -LiteralPath $transientPlanPath) {
        throw 'Transient Terraform plan file was not removed.'
    }
    $azCommands = Get-Content -LiteralPath $azCommandRecord -Raw
    if ($azCommands -notmatch 'account get-access-token --scope api://fabric-terraform-provider/\.default') {
        throw 'Fabric provider app scope token was not preflighted.'
    }
    if ($azCommands -notmatch 'account get-access-token --resource https://api\.fabric\.microsoft\.com') {
        throw 'Fabric API resource token was not preflighted.'
    }
    if ($azCommands -notmatch "account set --subscription $([regex]::Escape($mockSubscriptionId))") {
        throw 'Original Azure CLI subscription was not restored.'
    }
    foreach ($name in @('ARM_USE_CLI', 'FABRIC_USE_CLI', 'ARM_STORAGE_USE_AZUREAD')) {
        if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name, 'Process'))) {
            throw "Provider authentication variable $name was not restored."
        }
    }

    $env:MOCK_FABRIC_TOKEN_REQUIRES_LOGIN = 'true'
    Remove-Item -LiteralPath $fabricLoginMarker -Force -ErrorAction SilentlyContinue
    try {
        & $deploymentScript -Stage dev -VariablesFile $variablesPath -PlanOnly `
            -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    finally {
        [Environment]::SetEnvironmentVariable('MOCK_FABRIC_TOKEN_REQUIRES_LOGIN', $null, 'Process')
    }
    if (-not (Test-Path -LiteralPath $fabricLoginMarker)) {
        throw 'Scoped Azure CLI login fallback was not invoked.'
    }
    $azCommands = Get-Content -LiteralPath $azCommandRecord -Raw
    if ($azCommands -notmatch 'login --allow-no-subscriptions --tenant .+ --scope api://fabric-terraform-provider/\.default') {
        throw 'Scoped Azure CLI login did not use the configured Fabric provider scope.'
    }

    $env:MOCK_FABRIC_TOKEN_FAILURE = 'true'
    $fabricTokenFailureRejected = $false
    try {
        & $deploymentScript -Stage dev -VariablesFile $variablesPath -PlanOnly -NonInteractive `
            -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    catch {
        $fabricTokenFailureRejected = $_.Exception.Message -match 'cannot acquire the required Fabric provider scope and API tokens'
    }
    finally {
        [Environment]::SetEnvironmentVariable('MOCK_FABRIC_TOKEN_FAILURE', $null, 'Process')
    }
    if (-not $fabricTokenFailureRejected) {
        throw 'Missing Fabric API access did not stop a noninteractive plan.'
    }

    foreach ($authenticationVariable in @('ARM_USE_CLI', 'ARM_ACCESS_KEY', 'ARM_SAS_TOKEN')) {
        [Environment]::SetEnvironmentVariable($authenticationVariable, 'set', 'Process')
        $authenticationOverrideRejected = $false
        try {
            & $deploymentScript -Stage dev -VariablesFile $variablesPath -PlanOnly -NonInteractive `
                -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
        }
        catch {
            $authenticationOverrideRejected = $_.Exception.Message -match 'conflicting environment variables'
        }
        finally {
            [Environment]::SetEnvironmentVariable($authenticationVariable, $null, 'Process')
        }
        if (-not $authenticationOverrideRejected) {
            throw "Provider authentication override $authenticationVariable was not rejected."
        }
    }

    $isolatedRepo = Join-Path $tempRoot 'isolated-repo'
    New-Item -ItemType Directory -Path (Join-Path $isolatedRepo 'scripts'), (Join-Path $isolatedRepo 'infra') -Force | Out-Null
    Copy-Item -LiteralPath $deploymentScript -Destination (Join-Path $isolatedRepo 'scripts/Deploy-FabricFoundation.ps1')
    Copy-Item -LiteralPath (Join-Path $repoRoot 'infra/backend.tf.example') -Destination (Join-Path $isolatedRepo 'infra/backend.tf.example')
    $isolatedStatePath = Join-Path $isolatedRepo 'infra/terraform.tfstate'
    [ordered]@{
        version           = 4
        terraform_version = '1.15.8'
        serial            = 1
        lineage           = [guid]::NewGuid().ToString()
        outputs           = [ordered]@{}
        resources         = @()
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $isolatedStatePath -Encoding utf8NoBOM
    $migrationConfiguration = $bootstrapConfiguration | ConvertTo-Json -Depth 20 | ConvertFrom-Json -Depth 20
    $migrationConfiguration.stateBackend.resourceGroupName = 'test-platform-rg'
    $migrationConfiguration.stateBackend.storageAccountName = 'teststateaccount'
    $migrationVariablesPath = Join-Path $tempRoot 'migration.json'
    $migrationConfiguration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $migrationVariablesPath -Encoding utf8NoBOM
    $env:MOCK_REMOTE_STATE_EXISTS = 'true'
    $existingRemoteStateRejected = $false
    try {
        & (Join-Path $isolatedRepo 'scripts/Deploy-FabricFoundation.ps1') -Stage bootstrap `
            -VariablesFile $migrationVariablesPath -PlanOnly -NonInteractive `
            -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    catch {
        $existingRemoteStateRejected = $_.Exception.Message -match 'Atomic creation of remote Terraform state failed'
    }
    finally {
        $env:MOCK_REMOTE_STATE_EXISTS = 'false'
    }
    if (-not $existingRemoteStateRejected) {
        throw 'Existing remote Terraform state did not block local state migration.'
    }
    if (Test-Path -LiteralPath (Join-Path $isolatedRepo 'infra/backend.tf')) {
        throw 'Backend declaration was created before remote state safety was established.'
    }
    $azCommands = Get-Content -LiteralPath $azCommandRecord -Raw
    if ($azCommands -notmatch 'storage blob upload .* --overwrite false --if-none-match \*') {
        throw 'Bootstrap state upload was not protected by an atomic create-only condition.'
    }

    Remove-Item -LiteralPath $remoteStatePath -Force -ErrorAction SilentlyContinue
    & (Join-Path $isolatedRepo 'scripts/Deploy-FabricFoundation.ps1') -Stage bootstrap `
        -VariablesFile $migrationVariablesPath -PlanOnly -NonInteractive `
        -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    if (-not (Test-Path -LiteralPath $remoteStatePath)) {
        throw 'Atomic upload did not create the mock remote state object.'
    }
    if (Test-Path -LiteralPath $isolatedStatePath) {
        throw 'Verified local Terraform state was not removed after atomic publication.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $isolatedRepo 'infra/backend.tf'))) {
        throw 'Backend declaration was not created after atomic state publication.'
    }

    Write-Output 'Deployment wrapper mocked integration test passed.'
}
finally {
    [Environment]::SetEnvironmentVariable('MOCK_VAR_FILE_RECORD', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_PLAN_FILE_RECORD', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_AZ_COMMAND_RECORD', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_REMOTE_STATE_EXISTS', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_FABRIC_LOGIN_MARKER', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_FABRIC_TOKEN_REQUIRES_LOGIN', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_SUBSCRIPTION_ID', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_TENANT_ID', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_USER_NAME', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_REMOTE_STATE_PATH', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_FABRIC_TOKEN_FAILURE', $null, 'Process')
    foreach ($entry in $originalEnvironment.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, 'Process')
    }
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}