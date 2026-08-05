[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$sourceRepoRoot = Split-Path -Parent $PSScriptRoot
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "fabric-teardown-test-$([guid]::NewGuid().ToString('N'))"
$isolatedRepo = Join-Path $tempRoot 'repo'
$mockBin = Join-Path $tempRoot 'bin'
$terraformLog = Join-Path $tempRoot 'terraform.log'
$azLog = Join-Path $tempRoot 'az.log'
$remoteStatePath = Join-Path $tempRoot 'remote-bootstrap.tfstate'
$accountShowMarker = Join-Path $tempRoot 'selected-account-show.marker'
$mockSubscriptionId = [guid]::NewGuid().ToString()
$mockTenantId = [guid]::NewGuid().ToString()
$mockUserName = "test-operator-$([guid]::NewGuid().ToString('N'))"
$authenticationVariablePattern = '^(?:ARM_|FABRIC_|AZURE_(?:ACCESS|CLIENT|TENANT|SUBSCRIPTION|FEDERATED_TOKEN)|ACTIONS_ID_TOKEN|SYSTEM_ACCESS|SYSTEM_OIDC)'
$conflictingVariables = @(Get-ChildItem Env: | Where-Object { $_.Name -match $authenticationVariablePattern } | Select-Object -ExpandProperty Name)
$originalEnvironment = @{}

function New-MockRemoteState {
    [ordered]@{
        version           = 4
        terraform_version = '1.15.8'
        serial            = 7
        lineage           = [guid]::NewGuid().ToString()
        outputs           = [ordered]@{}
        resources         = @()
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $remoteStatePath -Encoding utf8NoBOM
}

function Invoke-InteractiveTeardown {
    param([string[]]$InputLines)

    $processInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $processInfo.FileName = (Get-Command pwsh -ErrorAction Stop).Source
    $processInfo.UseShellExecute = $false
    $processInfo.RedirectStandardInput = $true
    $processInfo.RedirectStandardOutput = $true
    $processInfo.RedirectStandardError = $true
    foreach ($argument in @(
            '-NoProfile', '-File', (Join-Path $isolatedRepo 'scripts/Destroy-FabricFoundation.ps1'),
            '-FabricTenantPrerequisitesConfirmed',
            '-TerraformExecutable', (Join-Path $mockBin 'terraform-mock.ps1'),
            '-AzureCliExecutable', (Join-Path $mockBin 'az-mock.ps1')
        )) {
        $processInfo.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $processInfo
    if (-not $process.Start()) {
        throw 'Unable to start the teardown test process.'
    }
    foreach ($line in $InputLines) {
        $process.StandardInput.WriteLine($line)
    }
    $process.StandardInput.Close()
    $standardOutput = $process.StandardOutput.ReadToEndAsync()
    $standardError = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()

    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Output   = $standardOutput.Result
        Error    = $standardError.Result
    }
}

New-Item -ItemType Directory -Path @(
    (Join-Path $isolatedRepo 'scripts'),
    (Join-Path $isolatedRepo 'deployment'),
    (Join-Path $isolatedRepo 'infra/environments/dev'),
    (Join-Path $isolatedRepo 'infra/environments/prod'),
    $mockBin
) -Force | Out-Null

Copy-Item -LiteralPath (Join-Path $sourceRepoRoot 'scripts/Deploy-FabricFoundation.ps1') -Destination (Join-Path $isolatedRepo 'scripts/Deploy-FabricFoundation.ps1')
Copy-Item -LiteralPath (Join-Path $sourceRepoRoot 'scripts/Destroy-FabricFoundation.ps1') -Destination (Join-Path $isolatedRepo 'scripts/Destroy-FabricFoundation.ps1')
Copy-Item -LiteralPath (Join-Path $sourceRepoRoot 'infra/teardown_override.tf.example') -Destination (Join-Path $isolatedRepo 'infra/teardown_override.tf.example')
Set-Content -LiteralPath (Join-Path $isolatedRepo '.gitignore') -Value "/deployment/*.local.json`n/infra/backend.tf`n**/.terraform/*`n*.tfstate`n*.tfstate.*`n*_override.tf" -Encoding utf8NoBOM
Set-Content -LiteralPath (Join-Path $isolatedRepo 'infra/backend.tf.example') -Value "terraform {`n  backend `"azurerm`" {}`n}" -Encoding utf8NoBOM
& git init --quiet $isolatedRepo
if ($LASTEXITCODE -ne 0) {
    throw 'Unable to initialize the isolated teardown test repository.'
}

$bootstrapConfiguration = [ordered]@{
    schemaVersion     = 1
    subscription      = 'test-subscription'
    location          = 'uksouth'
    resourceSuffix    = 'demo01'
    owner             = 'platform-team'
    costCenter        = 'demo'
    githubRepository  = 'owner/repository'
    budgets           = [ordered]@{
        devAmount     = 0
        prodAmount    = 0
        startDate     = $null
        contactEmails = @()
    }
    enableDeleteLocks = $true
    stateBackend      = [ordered]@{
        resourceGroupName  = 'rg-ukhealth-fabric-platform-uksouth'
        storageAccountName = 'stukhealthtfstatedemo01'
        containerName       = 'tfstate'
        key                 = 'bootstrap.tfstate'
    }
}

$environmentConfiguration = [ordered]@{
    schemaVersion                    = 1
    subscription                     = 'test-subscription'
    resourceSuffix                   = 'demo01'
    owner                            = 'platform-team'
    costCenter                       = 'demo'
    capacitySku                      = 'F2'
    fabricLoginScope                 = 'api://fabric-terraform-provider/.default'
    additionalCapacityAdministrators = @()
    workspaceGroups                  = [ordered]@{
        admin       = [guid]::NewGuid().ToString()
        contributor = ''
        viewer      = ''
    }
    stateBackend                    = [ordered]@{
        resourceGroupName  = 'rg-ukhealth-fabric-platform-uksouth'
        storageAccountName = 'stukhealthtfstatedemo01'
        containerName       = 'tfstate'
        key                 = 'dev.tfstate'
    }
}

$bootstrapConfiguration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $isolatedRepo 'deployment/bootstrap.local.json') -Encoding utf8NoBOM
$environmentConfiguration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $isolatedRepo 'deployment/dev.local.json') -Encoding utf8NoBOM
$prodConfiguration = $environmentConfiguration | ConvertTo-Json -Depth 20 | ConvertFrom-Json -Depth 20
$prodConfiguration.stateBackend.key = 'prod.tfstate'
$prodConfiguration | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $isolatedRepo 'deployment/prod.local.json') -Encoding utf8NoBOM

$terraformMock = @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)

Add-Content -LiteralPath $env:MOCK_TERRAFORM_LOG -Value ($Arguments -join ' ') -Encoding utf8NoBOM
$chdirArgument = $Arguments | Where-Object { $_ -like '-chdir=*' } | Select-Object -First 1
$terraformRoot = if ($chdirArgument) { $chdirArgument.Substring('-chdir='.Length) } else { '' }

if ($Arguments -contains 'show' -and $Arguments -contains '-json') {
    $isEnvironment = $terraformRoot -match 'environments[/\\](dev|prod)$'
    $resources = if ($isEnvironment) {
        $stage = $Matches[1]
        $workspaceSuffix = if ($stage -eq 'dev') { 'Dev' } else { 'Prod' }
        if ($env:MOCK_PARTIAL_ENV_STATE -eq 'true') {
            @(
                [ordered]@{
                    address = 'module.fabric_environment.fabric_workspace_role_assignment.groups["admins"]'
                    mode    = 'managed'
                    values  = [ordered]@{}
                }
            )
        }
        else {
            $capacityName = if ($env:MOCK_FOREIGN_ENV_STATE -eq 'true') { 'foreigncapacity' } else { "fcukhealthfabric${stage}demo01" }
            @(
                [ordered]@{
                    address = 'module.fabric_environment.azurerm_fabric_capacity.this'
                    mode    = 'managed'
                    values  = [ordered]@{
                        name                = $capacityName
                        resource_group_name = "rg-ukhealth-fabric-$stage-uksouth"
                    }
                },
                [ordered]@{
                    address = 'module.fabric_environment.fabric_workspace.this'
                    mode    = 'managed'
                    values  = [ordered]@{ display_name = "UK Health Fabric Demo - $workspaceSuffix" }
                }
            )
        }
    }
    else {
        $storageName = if ($env:MOCK_FOREIGN_STATE -eq 'true') { 'foreignstateaccount' } else { 'stukhealthtfstatedemo01' }
        $bootstrapResources = @(
            [ordered]@{ address = 'azurerm_resource_group.platform'; mode = 'managed'; values = [ordered]@{ name = 'rg-ukhealth-fabric-platform-uksouth' } },
            [ordered]@{ address = 'azurerm_resource_group.dev'; mode = 'managed'; values = [ordered]@{ name = 'rg-ukhealth-fabric-dev-uksouth' } },
            [ordered]@{ address = 'azurerm_resource_group.prod'; mode = 'managed'; values = [ordered]@{ name = 'rg-ukhealth-fabric-prod-uksouth' } },
            [ordered]@{ address = 'azurerm_storage_account.state'; mode = 'managed'; values = [ordered]@{ name = $storageName } },
            [ordered]@{ address = 'azurerm_storage_container.state'; mode = 'managed'; values = [ordered]@{ name = 'tfstate' } },
            [ordered]@{ address = 'azurerm_log_analytics_workspace.platform'; mode = 'managed'; values = [ordered]@{ name = 'log-ukhealth-fabric-platform-uksouth' } },
            [ordered]@{ address = 'azurerm_user_assigned_identity.github'; mode = 'managed'; values = [ordered]@{ name = 'id-ukhealth-fabric-github-uksouth' } }
        )
        if ($env:MOCK_PARTIAL_BOOTSTRAP_STATE -eq 'true') {
            @($bootstrapResources | Where-Object { $_.address -ne 'azurerm_resource_group.platform' })
        }
        else {
            $bootstrapResources
        }
    }
    $rootModule = if ($isEnvironment) {
        [ordered]@{
            child_modules = @(
                [ordered]@{ address = 'module.fabric_environment'; resources = $resources }
            )
        }
    }
    else {
        [ordered]@{ resources = $resources }
    }
    [ordered]@{
        format_version = '1.0'
        values         = [ordered]@{ root_module = $rootModule }
    } | ConvertTo-Json -Depth 20 -Compress
}
elseif ($Arguments -contains 'state' -and $Arguments -contains 'pull') {
    $backendPath = Join-Path $terraformRoot 'backend.tf'
    $statePath = if (Test-Path -LiteralPath $backendPath) {
        $env:MOCK_REMOTE_STATE_PATH
    }
    else {
        Join-Path $terraformRoot 'terraform.tfstate'
    }
    Get-Content -LiteralPath $statePath -Raw
}
elseif ($Arguments -contains 'state' -and $Arguments -contains 'list') {
    Write-Output ''
}
elseif ($Arguments -contains 'plan') {
    if ($Arguments -notcontains '-destroy') {
        throw 'Every teardown plan must use -destroy.'
    }
    $planArgument = $Arguments | Where-Object { $_ -like '-out=*' } | Select-Object -First 1
    $variablesArgument = $Arguments | Where-Object { $_ -like '-var-file=*' } | Select-Object -First 1
    if (-not $planArgument -or -not $variablesArgument) {
        throw 'Teardown plan requires explicit plan and variables files.'
    }
    Set-Content -LiteralPath $planArgument.Substring('-out='.Length) -Value 'mock destroy plan' -Encoding utf8NoBOM
}
elseif ($Arguments -contains 'apply' -and $env:MOCK_BOOTSTRAP_APPLY_FAILURE -eq 'true' -and $terraformRoot -match '[/\\]infra$') {
    $planPath = [string]$Arguments[-1]
    if ($planPath -match 'bootstrap-final') {
        exit 1
    }
}
exit 0
'@

$azMock = @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)

Add-Content -LiteralPath $env:MOCK_AZ_LOG -Value ($Arguments -join ' ') -Encoding utf8NoBOM
if ($Arguments.Count -ge 2 -and $Arguments[0] -eq 'account' -and $Arguments[1] -eq 'show') {
    if ($env:MOCK_SELECTED_ACCOUNT_SHOW_FAILURE -eq 'true') {
        if (Test-Path -LiteralPath $env:MOCK_ACCOUNT_SHOW_MARKER) {
            exit 1
        }
        Set-Content -LiteralPath $env:MOCK_ACCOUNT_SHOW_MARKER -Value 'initial-show-completed' -Encoding utf8NoBOM
    }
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
    Write-Output '2099-01-01 00:00:00.000000'
}
elseif ($Arguments.Count -ge 3 -and $Arguments[0] -eq 'storage' -and $Arguments[1] -eq 'blob' -and $Arguments[2] -eq 'show') {
    Write-Output 'etag-test'
}
elseif ($Arguments.Count -ge 3 -and $Arguments[0] -eq 'storage' -and $Arguments[1] -eq 'blob' -and $Arguments[2] -eq 'delete') {
    if ($env:MOCK_DELETE_FAILURE -eq 'true') {
        if ($env:MOCK_BACKEND_RESTORE_FAILURE -eq 'true') {
            New-Item -ItemType Directory -Path $env:MOCK_BACKEND_PATH -Force | Out-Null
        }
        exit 1
    }
    Remove-Item -LiteralPath $env:MOCK_REMOTE_STATE_PATH -Force
}
exit 0
'@

$terraformMockPath = Join-Path $mockBin 'terraform-mock.ps1'
$azMockPath = Join-Path $mockBin 'az-mock.ps1'
Set-Content -LiteralPath $terraformMockPath -Value $terraformMock -Encoding utf8NoBOM
Set-Content -LiteralPath $azMockPath -Value $azMock -Encoding utf8NoBOM

$env:MOCK_TERRAFORM_LOG = $terraformLog
$env:MOCK_AZ_LOG = $azLog
$env:MOCK_REMOTE_STATE_PATH = $remoteStatePath
$env:MOCK_SUBSCRIPTION_ID = $mockSubscriptionId
$env:MOCK_TENANT_ID = $mockTenantId
$env:MOCK_USER_NAME = $mockUserName
$env:MOCK_ACCOUNT_SHOW_MARKER = $accountShowMarker
$env:MOCK_BACKEND_PATH = Join-Path $isolatedRepo 'infra/backend.tf'
foreach ($name in $conflictingVariables) {
    $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    [Environment]::SetEnvironmentVariable($name, $null, 'Process')
}

try {
    New-MockRemoteState
    $preexistingOverridePath = Join-Path $isolatedRepo 'infra/teardown_override.tf'
    $preexistingBackendPath = Join-Path $isolatedRepo 'infra/backend.tf'
    Copy-Item -LiteralPath (Join-Path $isolatedRepo 'infra/teardown_override.tf.example') -Destination $preexistingOverridePath
    Set-Content -LiteralPath $preexistingBackendPath -Value "terraform {`n  backend `"azurerm`" {`n    use_azuread_auth = true`n  }`n}" -Encoding utf8NoBOM
    & (Join-Path $isolatedRepo 'scripts/Destroy-FabricFoundation.ps1') -PlanOnly -NonInteractive `
        -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath

    $terraformCommands = @(Get-Content -LiteralPath $terraformLog)
    $reviewPlans = @($terraformCommands | Where-Object { $_ -match ' plan ' -and $_ -notmatch '-target=' })
    if ($reviewPlans.Count -ne 3) {
        throw 'Plan-only teardown did not produce exactly three review plans.'
    }
    if ($reviewPlans[0] -notmatch 'environments[/\\]prod' -or $reviewPlans[1] -notmatch 'environments[/\\]dev' -or $reviewPlans[2] -notmatch '[/\\]infra plan') {
        throw 'Teardown plans were not generated in prod, dev, bootstrap order.'
    }
    if (@($terraformCommands | Where-Object { $_ -match ' apply ' }).Count -ne 0) {
        throw 'Plan-only teardown invoked Terraform apply.'
    }
    if (-not (Test-Path -LiteralPath $preexistingOverridePath)) {
        throw 'A pre-existing teardown override was removed after planning.'
    }
    if (-not (Test-Path -LiteralPath $preexistingBackendPath)) {
        throw 'A pre-existing custom backend declaration was removed after planning.'
    }
    foreach ($stage in @('bootstrap', 'dev', 'prod')) {
        if (-not (Test-Path -LiteralPath (Join-Path $isolatedRepo "deployment/$stage.local.json"))) {
            throw 'Plan-only teardown removed deployment configuration.'
        }
    }
    Remove-Item -LiteralPath $preexistingOverridePath, $preexistingBackendPath -Force

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $env:MOCK_FOREIGN_STATE = 'true'
    $foreignStateRejected = $false
    try {
        & (Join-Path $isolatedRepo 'scripts/Destroy-FabricFoundation.ps1') -PlanOnly -NonInteractive `
            -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    catch {
        $foreignStateRejected = $_.Exception.Message -match 'does not match the expected name'
    }
    finally {
        [Environment]::SetEnvironmentVariable('MOCK_FOREIGN_STATE', $null, 'Process')
    }
    if (-not $foreignStateRejected) {
        throw 'A foreign bootstrap state was accepted for teardown.'
    }
    if (Test-Path -LiteralPath (Join-Path $isolatedRepo 'infra/teardown_override.tf')) {
        throw 'Generated teardown override remained after foreign-state rejection.'
    }

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $env:MOCK_PARTIAL_ENV_STATE = 'true'
    $partialEnvironmentStateRejected = $false
    try {
        & (Join-Path $isolatedRepo 'scripts/Destroy-FabricFoundation.ps1') -PlanOnly -NonInteractive `
            -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    catch {
        $partialEnvironmentStateRejected = $_.Exception.Message -match 'missing required foundation anchor'
    }
    finally {
        [Environment]::SetEnvironmentVariable('MOCK_PARTIAL_ENV_STATE', $null, 'Process')
    }
    if (-not $partialEnvironmentStateRejected) {
        throw 'A non-empty environment state without its capacity anchor was accepted.'
    }

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $env:MOCK_PARTIAL_BOOTSTRAP_STATE = 'true'
    $partialBootstrapStateRejected = $false
    try {
        & (Join-Path $isolatedRepo 'scripts/Destroy-FabricFoundation.ps1') -PlanOnly -NonInteractive `
            -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    catch {
        $partialBootstrapStateRejected = $_.Exception.Message -match 'Non-empty bootstrap state is missing required foundation anchor'
    }
    finally {
        [Environment]::SetEnvironmentVariable('MOCK_PARTIAL_BOOTSTRAP_STATE', $null, 'Process')
    }
    if (-not $partialBootstrapStateRejected) {
        throw 'A non-empty bootstrap state without its platform anchor was accepted.'
    }

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $env:MOCK_FOREIGN_ENV_STATE = 'true'
    $foreignEnvironmentStateRejected = $false
    try {
        & (Join-Path $isolatedRepo 'scripts/Destroy-FabricFoundation.ps1') -PlanOnly -NonInteractive `
            -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    catch {
        $foreignEnvironmentStateRejected = $_.Exception.Message -match 'does not match the expected name'
    }
    finally {
        [Environment]::SetEnvironmentVariable('MOCK_FOREIGN_ENV_STATE', $null, 'Process')
    }
    if (-not $foreignEnvironmentStateRejected) {
        throw 'A foreign environment capacity was accepted for teardown.'
    }

    Remove-Item -LiteralPath $terraformLog, $azLog, $accountShowMarker -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $env:MOCK_SELECTED_ACCOUNT_SHOW_FAILURE = 'true'
    $contextFailureRejected = $false
    try {
        & (Join-Path $isolatedRepo 'scripts/Destroy-FabricFoundation.ps1') -PlanOnly -NonInteractive `
            -FabricTenantPrerequisitesConfirmed -TerraformExecutable $terraformMockPath -AzureCliExecutable $azMockPath
    }
    catch {
        $contextFailureRejected = $_.Exception.Message -match 'failed with exit code'
    }
    finally {
        [Environment]::SetEnvironmentVariable('MOCK_SELECTED_ACCOUNT_SHOW_FAILURE', $null, 'Process')
    }
    if (-not $contextFailureRejected) {
        throw 'Selected-account lookup failure did not stop teardown.'
    }
    $contextCommands = Get-Content -LiteralPath $azLog -Raw
    if ($contextCommands -notmatch "account set --subscription $([regex]::Escape($mockSubscriptionId))") {
        throw 'Original Azure CLI subscription was not restored after selected-account lookup failure.'
    }

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $firstCancellation = Invoke-InteractiveTeardown -InputLines @('STOP')
    if ($firstCancellation.ExitCode -ne 0 -or $firstCancellation.Output -notmatch 'Teardown cancelled') {
        throw 'The first teardown confirmation did not cancel cleanly.'
    }
    $terraformCommands = @(Get-Content -LiteralPath $terraformLog)
    if (@($terraformCommands | Where-Object { $_ -match ' apply ' }).Count -ne 0) {
        throw 'A rejected first teardown confirmation still invoked Terraform apply.'
    }
    if (-not (Test-Path -LiteralPath $remoteStatePath)) {
        throw 'A rejected first teardown confirmation changed remote state.'
    }

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $secondCancellation = Invoke-InteractiveTeardown -InputLines @('TEARDOWN demo01', 'STOP')
    $secondCancellationText = "$($secondCancellation.Output)`n$($secondCancellation.Error)"
    if ($secondCancellation.ExitCode -ne 0 -or $secondCancellationText -notmatch 'platform lock and remote bootstrap state remain intact') {
        throw 'The second teardown confirmation did not pause cleanly.'
    }
    $terraformCommands = @(Get-Content -LiteralPath $terraformLog)
    $applyCommands = @($terraformCommands | Where-Object { $_ -match ' apply ' })
    if ($applyCommands.Count -ne 3) {
        throw 'Second-confirmation cancellation did not stop after prod lock, prod, and dev applies.'
    }
    $lockPlans = @($terraformCommands | Where-Object { $_ -match ' plan ' -and $_ -match '-target=azurerm_management_lock' })
    if ($lockPlans.Count -ne 1 -or $lockPlans[0] -notmatch '-target=azurerm_management_lock\.prod') {
        throw 'Platform lock was changed before the second teardown confirmation.'
    }
    if (-not (Test-Path -LiteralPath $remoteStatePath)) {
        throw 'Remote state was changed before the second teardown confirmation.'
    }
    if (Test-Path -LiteralPath (Join-Path $isolatedRepo 'infra/terraform.tfstate')) {
        throw 'Local bootstrap state was created before the second teardown confirmation.'
    }

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $env:MOCK_DELETE_FAILURE = 'true'
    $rollbackResult = Invoke-InteractiveTeardown -InputLines @('TEARDOWN demo01', 'DESTROY BOOTSTRAP demo01')
    [Environment]::SetEnvironmentVariable('MOCK_DELETE_FAILURE', $null, 'Process')
    if ($rollbackResult.ExitCode -eq 0 -or $rollbackResult.Error -notmatch 'migration was rolled back') {
        throw "Conditional state-delete failure did not stop and roll back teardown. $($rollbackResult.Error)"
    }
    if (-not (Test-Path -LiteralPath $remoteStatePath)) {
        throw 'Remote state was lost during conditional-delete rollback.'
    }
    if (Test-Path -LiteralPath (Join-Path $isolatedRepo 'infra/terraform.tfstate')) {
        throw 'Local state remained after rollback to the remote backend.'
    }
    foreach ($stage in @('bootstrap', 'dev', 'prod')) {
        if (-not (Test-Path -LiteralPath (Join-Path $isolatedRepo "deployment/$stage.local.json"))) {
            throw 'Failed teardown removed deployment configuration needed for recovery.'
        }
    }

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $env:MOCK_DELETE_FAILURE = 'true'
    $env:MOCK_BACKEND_RESTORE_FAILURE = 'true'
    $restoreFailureResult = Invoke-InteractiveTeardown -InputLines @('TEARDOWN demo01', 'DESTROY BOOTSTRAP demo01')
    [Environment]::SetEnvironmentVariable('MOCK_DELETE_FAILURE', $null, 'Process')
    [Environment]::SetEnvironmentVariable('MOCK_BACKEND_RESTORE_FAILURE', $null, 'Process')
    $restoreFailureText = "$($restoreFailureResult.Output)`n$($restoreFailureResult.Error)"
    if ($restoreFailureResult.ExitCode -eq 0 -or $restoreFailureText -notmatch 'Remote bootstrap state remains authoritative') {
        throw 'Backend restoration obstruction did not stop with explicit authority guidance.'
    }
    if (-not (Test-Path -LiteralPath $remoteStatePath)) {
        throw 'Backend restoration obstruction lost authoritative remote state.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $isolatedRepo 'infra/terraform.tfstate'))) {
        throw 'Backend restoration obstruction did not retain the local state duplicate.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $isolatedRepo 'infra/backend.tf.teardown-backup'))) {
        throw 'Backend restoration obstruction did not retain the backend backup.'
    }
    Remove-Item -LiteralPath (Join-Path $isolatedRepo 'infra/backend.tf') -Recurse -Force
    Remove-Item -LiteralPath (Join-Path $isolatedRepo 'infra/terraform.tfstate') -Force
    Remove-Item -LiteralPath (Join-Path $isolatedRepo 'infra/backend.tf.teardown-backup') -Force

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $env:MOCK_BOOTSTRAP_APPLY_FAILURE = 'true'
    $applyFailureResult = Invoke-InteractiveTeardown -InputLines @('TEARDOWN demo01', 'DESTROY BOOTSTRAP demo01')
    [Environment]::SetEnvironmentVariable('MOCK_BOOTSTRAP_APPLY_FAILURE', $null, 'Process')
    if ($applyFailureResult.ExitCode -eq 0 -or $applyFailureResult.Error -notmatch 'failed with exit code') {
        throw 'Final bootstrap apply failure did not stop teardown.'
    }
    if (-not (Test-Path -LiteralPath (Join-Path $isolatedRepo 'infra/terraform.tfstate'))) {
        throw 'Final bootstrap apply failure did not retain authoritative local state.'
    }
    if (Test-Path -LiteralPath $remoteStatePath) {
        throw 'Final bootstrap apply failure recreated the removed remote state.'
    }
    foreach ($stage in @('bootstrap', 'dev', 'prod')) {
        if (-not (Test-Path -LiteralPath (Join-Path $isolatedRepo "deployment/$stage.local.json"))) {
            throw 'Final bootstrap apply failure removed recovery configuration.'
        }
    }
    Remove-Item -LiteralPath (Join-Path $isolatedRepo 'infra/terraform.tfstate') -Force

    Remove-Item -LiteralPath $terraformLog, $azLog -Force -ErrorAction SilentlyContinue
    New-MockRemoteState
    $successResult = Invoke-InteractiveTeardown -InputLines @('TEARDOWN demo01', 'DESTROY BOOTSTRAP demo01')
    if ($successResult.ExitCode -ne 0) {
        throw "Mocked full teardown failed. $($successResult.Error)"
    }

    $terraformCommands = @(Get-Content -LiteralPath $terraformLog)
    $applyCommands = @($terraformCommands | Where-Object { $_ -match ' apply ' })
    if ($applyCommands.Count -ne 5) {
        throw 'Full teardown did not apply prod lock, prod, dev, platform lock, and bootstrap plans.'
    }
    if (
        $applyCommands[0] -notmatch '[/\\]infra apply' -or
        $applyCommands[1] -notmatch 'environments[/\\]prod' -or
        $applyCommands[2] -notmatch 'environments[/\\]dev' -or
        $applyCommands[3] -notmatch '[/\\]infra apply'
    ) {
        throw 'Delete locks were not removed at the protected resource boundaries.'
    }
    $lockPlans = @($terraformCommands | Where-Object { $_ -match ' plan ' -and $_ -match '-target=azurerm_management_lock' })
    if (
        $lockPlans.Count -ne 2 -or
        $lockPlans[0] -notmatch '-target=azurerm_management_lock\.prod' -or
        $lockPlans[1] -notmatch '-target=azurerm_management_lock\.platform'
    ) {
        throw 'Terraform-managed delete locks were not removed individually in prod, platform order.'
    }
    foreach ($stagePattern in @('environments[/\\]prod', 'environments[/\\]dev')) {
        if (@($terraformCommands | Where-Object { $_ -match ' plan ' -and $_ -match $stagePattern }).Count -ne 2) {
            throw "The $stagePattern environment was not replanned immediately for execution."
        }
    }
    $azCommands = Get-Content -LiteralPath $azLog -Raw
    if ($azCommands -notmatch 'storage blob delete .* --if-match etag-test') {
        throw 'Remote bootstrap state was not deleted with its expected ETag.'
    }
    if (Test-Path -LiteralPath $remoteStatePath) {
        throw 'Remote bootstrap state remained after successful localization.'
    }
    foreach ($stage in @('bootstrap', 'dev', 'prod')) {
        if (Test-Path -LiteralPath (Join-Path $isolatedRepo "deployment/$stage.local.json")) {
            throw 'Successful teardown did not remove generated deployment configuration.'
        }
    }
    foreach ($path in @(
            (Join-Path $isolatedRepo 'infra/backend.tf'),
            (Join-Path $isolatedRepo 'infra/terraform.tfstate'),
            (Join-Path $isolatedRepo 'infra/teardown_override.tf')
        )) {
        if (Test-Path -LiteralPath $path) {
            throw "Successful teardown left generated file: $path"
        }
    }
    foreach ($name in @('ARM_USE_CLI', 'FABRIC_USE_CLI', 'ARM_STORAGE_USE_AZUREAD')) {
        if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name, 'Process'))) {
            throw "Provider environment variable $name was not restored."
        }
    }

    Write-Output 'Teardown wrapper mocked integration test passed.'
}
finally {
    foreach ($name in @(
            'MOCK_TERRAFORM_LOG', 'MOCK_AZ_LOG', 'MOCK_REMOTE_STATE_PATH', 'MOCK_SUBSCRIPTION_ID',
            'MOCK_TENANT_ID', 'MOCK_USER_NAME', 'MOCK_DELETE_FAILURE', 'MOCK_FOREIGN_STATE',
            'MOCK_BOOTSTRAP_APPLY_FAILURE', 'MOCK_PARTIAL_ENV_STATE', 'MOCK_FOREIGN_ENV_STATE',
            'MOCK_PARTIAL_BOOTSTRAP_STATE', 'MOCK_SELECTED_ACCOUNT_SHOW_FAILURE', 'MOCK_ACCOUNT_SHOW_MARKER',
            'MOCK_BACKEND_RESTORE_FAILURE', 'MOCK_BACKEND_PATH'
        )) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
    foreach ($entry in $originalEnvironment.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, 'Process')
    }
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}