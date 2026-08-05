[CmdletBinding()]
param(
    [string]$BootstrapVariablesFile,

    [string]$DevVariablesFile,

    [string]$ProdVariablesFile,

    [switch]$PlanOnly,

    [switch]$NonInteractive,

    [switch]$FabricTenantPrerequisitesConfirmed,

    [string]$TerraformExecutable = 'terraform',

    [string]$AzureCliExecutable = 'az'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$repoRoot = Split-Path -Parent $PSScriptRoot
$deploymentDirectory = Join-Path $repoRoot 'deployment'
$deploymentScript = Join-Path $PSScriptRoot 'Deploy-FabricFoundation.ps1'
$authenticationVariablePattern = '^(?:ARM_|FABRIC_|AZURE_(?:ACCESS|CLIENT|TENANT|SUBSCRIPTION|FEDERATED_TOKEN)|ACTIONS_ID_TOKEN|SYSTEM_ACCESS|SYSTEM_OIDC)'
$temporaryPaths = [System.Collections.Generic.List[string]]::new()
$bootstrapBackendCreated = $false
$teardownOverrideCreated = $false
$teardownCompleted = $false
$backendRollbackUnresolved = $false
$originalSubscriptionIdForRestore = $null
$teardownOverridePath = Join-Path $repoRoot 'infra/teardown_override.tf'
$teardownOverrideTemplatePath = Join-Path $repoRoot 'infra/teardown_override.tf.example'
$bootstrapBackendPath = Join-Path $repoRoot 'infra/backend.tf'
$bootstrapBackendBackupPath = Join-Path $repoRoot 'infra/backend.tf.teardown-backup'
$bootstrapBackendTemplatePath = Join-Path $repoRoot 'infra/backend.tf.example'
$preserveBootstrapBackend = $false
$existingBackendPath = if (Test-Path -LiteralPath $bootstrapBackendPath) {
    $bootstrapBackendPath
}
elseif (Test-Path -LiteralPath $bootstrapBackendBackupPath) {
    $bootstrapBackendBackupPath
}
else {
    $null
}
if ($existingBackendPath) {
    $existingBackendContent = (Get-Content -LiteralPath $existingBackendPath -Raw).Trim()
    $generatedBackendContent = (Get-Content -LiteralPath $bootstrapBackendTemplatePath -Raw).Trim()
    $preserveBootstrapBackend = $existingBackendContent -cne $generatedBackendContent
}

function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory)]
        [string]$Executable,

        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Executable failed with exit code $LASTEXITCODE."
    }
}

function Get-NativeCommandOutput {
    param(
        [Parameter(Mandatory)]
        [string]$Executable,

        [Parameter(Mandatory)]
        [string[]]$Arguments,

        [switch]$AllowFailure
    )

    $output = & $Executable @Arguments 2>$null
    $exitCode = $LASTEXITCODE
    if ($exitCode -ne 0 -and -not $AllowFailure) {
        throw "$Executable failed with exit code $exitCode."
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = ($output -join "`n")
    }
}

function Add-TemporaryPath {
    param([string]$Path)

    $temporaryPaths.Add($Path)
    return $Path
}

function Get-VariablesPath {
    param(
        [string]$Stage,
        [string]$ExplicitPath
    )

    $path = if ([string]::IsNullOrWhiteSpace($ExplicitPath)) {
        Join-Path $deploymentDirectory "$Stage.local.json"
    }
    else {
        [System.IO.Path]::GetFullPath($ExplicitPath)
    }

    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "The $Stage deployment variables file is required for teardown: $path"
    }
    return $path
}

function Get-TerraformRoot {
    param([string]$Stage)

    if ($Stage -eq 'bootstrap') {
        return (Join-Path $repoRoot 'infra')
    }
    return (Join-Path $repoRoot "infra/environments/$Stage")
}

function Get-BackendArguments {
    param([psobject]$StateBackend)

    return @(
        "-backend-config=resource_group_name=$($StateBackend.resourceGroupName)",
        "-backend-config=storage_account_name=$($StateBackend.storageAccountName)",
        "-backend-config=container_name=$($StateBackend.containerName)",
        "-backend-config=key=$($StateBackend.key)",
        '-backend-config=use_azuread_auth=true'
    )
}

function Assert-ConfigurationConsistency {
    param([hashtable]$Configurations)

    $bootstrap = $Configurations.bootstrap
    foreach ($stage in @('dev', 'prod')) {
        $configuration = $Configurations[$stage]
        if (-not [string]$configuration.subscription.Equals([string]$bootstrap.subscription, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "The $stage and bootstrap subscription values must match for a full teardown."
        }
        if ([string]$configuration.resourceSuffix -cne [string]$bootstrap.resourceSuffix) {
            throw "The $stage and bootstrap resourceSuffix values must match for a full teardown."
        }
    }

    foreach ($propertyName in @('resourceGroupName', 'storageAccountName', 'containerName', 'key')) {
        if (
            $bootstrap.stateBackend.PSObject.Properties.Name -notcontains $propertyName -or
            [string]::IsNullOrWhiteSpace([string]$bootstrap.stateBackend.$propertyName)
        ) {
            throw "bootstrap.stateBackend.$propertyName is required for teardown."
        }
    }
    if ([string]$bootstrap.stateBackend.key -cne 'bootstrap.tfstate') {
        throw 'bootstrap.stateBackend.key must be bootstrap.tfstate for teardown.'
    }
    $expectedPlatformResourceGroup = 'rg-ukhealth-fabric-platform-uksouth'
    $expectedStorageAccount = "stukhealthtfstate$($bootstrap.resourceSuffix)"
    if ([string]$bootstrap.stateBackend.resourceGroupName -cne $expectedPlatformResourceGroup) {
        throw "bootstrap.stateBackend.resourceGroupName must be $expectedPlatformResourceGroup for this foundation."
    }
    if ([string]$bootstrap.stateBackend.storageAccountName -cne $expectedStorageAccount) {
        throw "bootstrap.stateBackend.storageAccountName must be $expectedStorageAccount for resourceSuffix $($bootstrap.resourceSuffix)."
    }
    if ([string]$bootstrap.stateBackend.containerName -cne 'tfstate') {
        throw 'bootstrap.stateBackend.containerName must be tfstate for this foundation.'
    }

    foreach ($stage in @('dev', 'prod')) {
        $environmentBackend = $Configurations[$stage].stateBackend
        foreach ($propertyName in @('resourceGroupName', 'storageAccountName', 'containerName')) {
            if ([string]$environmentBackend.$propertyName -cne [string]$bootstrap.stateBackend.$propertyName) {
                throw "The $stage and bootstrap stateBackend.$propertyName values must match for a full teardown."
            }
        }
        if ([string]$environmentBackend.key -cne "$stage.tfstate") {
            throw "$stage.stateBackend.key must be $stage.tfstate for this foundation."
        }
    }
}

function Add-StateModuleResources {
    param(
        [psobject]$Module,
        [System.Collections.Generic.List[object]]$Resources
    )

    if ($null -eq $Module) {
        return
    }
    if ($Module.PSObject.Properties.Name -contains 'resources' -and $null -ne $Module.resources) {
        foreach ($resource in @($Module.resources)) {
            $Resources.Add($resource)
        }
    }
    if ($Module.PSObject.Properties.Name -contains 'child_modules' -and $null -ne $Module.child_modules) {
        foreach ($childModule in @($Module.child_modules)) {
            Add-StateModuleResources -Module $childModule -Resources $Resources
        }
    }
}

function Get-TerraformStateResources {
    param([string]$TerraformRoot)

    $showResult = Get-NativeCommandOutput -Executable $TerraformExecutable -Arguments @("-chdir=$TerraformRoot", 'show', '-json')
    try {
        $stateDocument = $showResult.Output | ConvertFrom-Json -Depth 100
    }
    catch {
        throw 'Terraform state cannot be parsed for foundation identity validation.'
    }

    $resources = [System.Collections.Generic.List[object]]::new()
    if (
        $stateDocument.PSObject.Properties.Name -contains 'values' -and $null -ne $stateDocument.values -and
        $stateDocument.values.PSObject.Properties.Name -contains 'root_module'
    ) {
        Add-StateModuleResources -Module $stateDocument.values.root_module -Resources $resources
    }
    return @($resources | ForEach-Object { $_ })
}

function Assert-ResourceValue {
    param(
        [hashtable]$ResourcesByAddress,
        [string]$Address,
        [string]$PropertyName,
        [string]$ExpectedValue
    )

    if (-not $ResourcesByAddress.ContainsKey($Address)) {
        return
    }
    $resource = $ResourcesByAddress[$Address]
    if (
        $null -eq $resource.values -or
        $resource.values.PSObject.Properties.Name -notcontains $PropertyName -or
        [string]$resource.values.$PropertyName -cne $ExpectedValue
    ) {
        throw "Terraform state resource $Address does not match the expected $PropertyName for this foundation."
    }
}

function Assert-TerraformStateIdentity {
    param(
        [string]$Stage,
        [psobject]$Configuration,
        [string]$TerraformRoot
    )

    $managedResources = @(Get-TerraformStateResources -TerraformRoot $TerraformRoot | Where-Object { $_.mode -eq 'managed' })
    if ($managedResources.Count -eq 0) {
        return
    }

    $allowedAddressPattern = if ($Stage -eq 'bootstrap') {
        '^(?:azurerm_resource_group\.(?:platform|dev|prod)|azurerm_storage_account\.state|azurerm_storage_container\.state|azurerm_log_analytics_workspace\.platform|azurerm_monitor_diagnostic_setting\.state_blob|azurerm_user_assigned_identity\.github|azurerm_federated_identity_credential\.github\["(?:dev|prod)"\]|azurerm_role_definition\.fabric_capacity_operator|azurerm_role_assignment\.(?:bootstrap_state|github_state)|azurerm_role_assignment\.github_capacity\["(?:dev|prod)"\]|azurerm_consumption_budget_resource_group\.(?:dev|prod)\[0\]|azurerm_management_lock\.(?:platform|prod)\[0\])$'
    }
    else {
        '^module\.fabric_environment\.(?:azurerm_fabric_capacity\.this|fabric_workspace\.this|fabric_workspace_role_assignment\.groups\["(?:admins|contributors|viewers)"\])$'
    }
    $unexpectedAddresses = @($managedResources | ForEach-Object { [string]$_.address } | Where-Object { $_ -notmatch $allowedAddressPattern })
    if ($unexpectedAddresses.Count -gt 0) {
        throw "The $Stage state contains resources outside this foundation: $($unexpectedAddresses -join ', ')."
    }

    $resourcesByAddress = @{}
    foreach ($resource in $managedResources) {
        $resourcesByAddress[[string]$resource.address] = $resource
    }

    if ($Stage -eq 'bootstrap') {
        $localStateExists = Test-Path -LiteralPath (Join-Path $TerraformRoot 'terraform.tfstate')
        if (-not $resourcesByAddress.ContainsKey('azurerm_resource_group.platform')) {
            throw 'Non-empty bootstrap state is missing required foundation anchor azurerm_resource_group.platform.'
        }
        if (-not $localStateExists) {
            foreach ($requiredAddress in @('azurerm_storage_account.state', 'azurerm_storage_container.state')) {
                if (-not $resourcesByAddress.ContainsKey($requiredAddress)) {
                    throw "Remote bootstrap state is missing required foundation resource $requiredAddress."
                }
            }
        }
        Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address 'azurerm_resource_group.platform' -PropertyName 'name' -ExpectedValue 'rg-ukhealth-fabric-platform-uksouth'
        Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address 'azurerm_resource_group.dev' -PropertyName 'name' -ExpectedValue 'rg-ukhealth-fabric-dev-uksouth'
        Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address 'azurerm_resource_group.prod' -PropertyName 'name' -ExpectedValue 'rg-ukhealth-fabric-prod-uksouth'
        Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address 'azurerm_storage_account.state' -PropertyName 'name' -ExpectedValue "stukhealthtfstate$($Configuration.resourceSuffix)"
        Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address 'azurerm_storage_container.state' -PropertyName 'name' -ExpectedValue 'tfstate'
        Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address 'azurerm_log_analytics_workspace.platform' -PropertyName 'name' -ExpectedValue 'log-ukhealth-fabric-platform-uksouth'
        Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address 'azurerm_user_assigned_identity.github' -PropertyName 'name' -ExpectedValue 'id-ukhealth-fabric-github-uksouth'
        return
    }

    $capacityAddress = 'module.fabric_environment.azurerm_fabric_capacity.this'
    $workspaceAddress = 'module.fabric_environment.fabric_workspace.this'
    if (-not $resourcesByAddress.ContainsKey($capacityAddress)) {
        throw "Non-empty $Stage state is missing required foundation anchor $capacityAddress."
    }
    Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address $capacityAddress -PropertyName 'name' -ExpectedValue "fcukhealthfabric$Stage$($Configuration.resourceSuffix)"
    Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address $capacityAddress -PropertyName 'resource_group_name' -ExpectedValue "rg-ukhealth-fabric-$Stage-uksouth"
    $workspaceName = if ($Stage -eq 'dev') { 'UK Health Fabric Demo - Dev' } else { 'UK Health Fabric Demo - Prod' }
    Assert-ResourceValue -ResourcesByAddress $resourcesByAddress -Address $workspaceAddress -PropertyName 'display_name' -ExpectedValue $workspaceName
}

function New-TerraformVariablesFile {
    param(
        [string]$Stage,
        [psobject]$Configuration
    )

    $values = if ($Stage -eq 'bootstrap') {
        $budgets = $Configuration.budgets
        $bootstrapValues = [ordered]@{
            location              = [string]$Configuration.location
            resource_suffix       = [string]$Configuration.resourceSuffix
            owner                 = [string]$Configuration.owner
            cost_center           = [string]$Configuration.costCenter
            github_repository     = [string]$Configuration.githubRepository
            dev_budget_amount     = [decimal]$budgets.devAmount
            prod_budget_amount    = [decimal]$budgets.prodAmount
            budget_contact_emails = @($budgets.contactEmails)
            enable_delete_locks   = [bool]$Configuration.enableDeleteLocks
        }
        if ($null -ne $budgets.startDate -and -not [string]::IsNullOrWhiteSpace([string]$budgets.startDate)) {
            $bootstrapValues.budget_start_date = [string]$budgets.startDate
        }
        $bootstrapValues
    }
    else {
        $assignments = [ordered]@{
            admins = [ordered]@{
                principal_id = [string]$Configuration.workspaceGroups.admin
                role         = 'Admin'
            }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$Configuration.workspaceGroups.contributor)) {
            $assignments.contributors = [ordered]@{
                principal_id = [string]$Configuration.workspaceGroups.contributor
                role         = 'Contributor'
            }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$Configuration.workspaceGroups.viewer)) {
            $assignments.viewers = [ordered]@{
                principal_id = [string]$Configuration.workspaceGroups.viewer
                role         = 'Viewer'
            }
        }

        [ordered]@{
            resource_suffix                    = [string]$Configuration.resourceSuffix
            capacity_sku                       = [string]$Configuration.capacitySku
            additional_capacity_administrators = @($Configuration.additionalCapacityAdministrators)
            workspace_role_assignments         = $assignments
            owner                              = [string]$Configuration.owner
            cost_center                        = [string]$Configuration.costCenter
        }
    }

    $path = Add-TemporaryPath -Path (Join-Path ([System.IO.Path]::GetTempPath()) "fabric-foundation-destroy-$Stage-$([guid]::NewGuid().ToString('N')).tfvars.json")
    ConvertTo-Json -InputObject $values -Depth 20 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
    return $path
}

function Ensure-CommandPrerequisites {
    foreach ($commandName in @($TerraformExecutable, $AzureCliExecutable, 'git')) {
        if (-not (Get-Command $commandName -ErrorAction SilentlyContinue)) {
            throw "$commandName is required but was not found on PATH."
        }
    }
}

function Assert-AzureCliAuthenticationIsolation {
    $conflictingVariables = @(Get-ChildItem Env: | Where-Object {
            $_.Name -match $authenticationVariablePattern -and -not [string]::IsNullOrWhiteSpace($_.Value)
        } | Select-Object -ExpandProperty Name)

    if ($conflictingVariables.Count -gt 0) {
        throw "The teardown wrapper requires Azure CLI authentication, but conflicting environment variables are set: $($conflictingVariables -join ', '). Start a clean shell or unset them."
    }
}

function Set-AzureCliProviderEnvironment {
    $values = @{
        ARM_USE_CLI             = 'true'
        FABRIC_USE_CLI          = 'true'
        ARM_STORAGE_USE_AZUREAD = 'true'
    }
    $originalValues = @{}
    foreach ($entry in $values.GetEnumerator()) {
        $originalValues[$entry.Key] = [Environment]::GetEnvironmentVariable($entry.Key, 'Process')
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, 'Process')
    }
    return $originalValues
}

function Restore-ProviderEnvironment {
    param([hashtable]$OriginalValues)

    foreach ($entry in $OriginalValues.GetEnumerator()) {
        [Environment]::SetEnvironmentVariable($entry.Key, $entry.Value, 'Process')
    }
}

function Ensure-AzureContext {
    param([psobject]$Configuration)

    $accountResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @('account', 'show', '--only-show-errors', '--output', 'json') -AllowFailure
    $originalSubscriptionId = $null
    if ($accountResult.ExitCode -eq 0) {
        $originalSubscriptionId = [string](($accountResult.Output | ConvertFrom-Json).id)
        $script:originalSubscriptionIdForRestore = $originalSubscriptionId
    }
    else {
        if ($NonInteractive) {
            throw 'Azure CLI is not signed in.'
        }
        $loginConfirmation = Read-Host 'Azure CLI is not signed in. Run az login now? (y/N)'
        if ($loginConfirmation -notmatch '^(?i)y(?:es)?$') {
            throw 'Azure CLI sign-in is required.'
        }
        Invoke-NativeCommand -Executable $AzureCliExecutable -Arguments @('login', '--only-show-errors')
        $signedInAccount = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @('account', 'show', '--only-show-errors', '--output', 'json')
        $originalSubscriptionId = [string](($signedInAccount.Output | ConvertFrom-Json).id)
        $script:originalSubscriptionIdForRestore = $originalSubscriptionId
    }

    Invoke-NativeCommand -Executable $AzureCliExecutable -Arguments @('account', 'set', '--subscription', [string]$Configuration.subscription, '--only-show-errors')
    $selectedAccount = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @('account', 'show', '--only-show-errors', '--output', 'json')
    $account = $selectedAccount.Output | ConvertFrom-Json
    Write-Host "Using Azure subscription: $($account.name)"
    return [pscustomobject]@{
        Account                = $account
        OriginalSubscriptionId = $originalSubscriptionId
    }
}

function Restore-AzureContext {
    param([string]$OriginalSubscriptionId)

    if ([string]::IsNullOrWhiteSpace($OriginalSubscriptionId)) {
        return
    }
    & $AzureCliExecutable account set --subscription $OriginalSubscriptionId --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Warning 'Unable to restore the original Azure CLI subscription context.'
    }
}

function Ensure-FabricApiAccess {
    param(
        [psobject]$Configuration,
        [psobject]$AzureContextState
    )

    $tenantId = [string]$AzureContextState.Account.tenantId
    $scopeArguments = @(
        'account', 'get-access-token', '--scope', [string]$Configuration.fabricLoginScope,
        '--tenant', $tenantId, '--query', 'expiresOn', '--output', 'tsv', '--only-show-errors'
    )
    $fabricArguments = @(
        'account', 'get-access-token', '--resource', 'https://api.fabric.microsoft.com',
        '--tenant', $tenantId, '--query', 'expiresOn', '--output', 'tsv', '--only-show-errors'
    )
    $scopeResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments $scopeArguments -AllowFailure
    $fabricResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments $fabricArguments -AllowFailure
    if (
        $scopeResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($scopeResult.Output) -and
        $fabricResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($fabricResult.Output)
    ) {
        return
    }

    if ($NonInteractive) {
        throw 'Azure CLI cannot acquire the required Fabric provider scope and API tokens for teardown.'
    }

    Write-Host 'Azure CLI needs a user-context token for the Microsoft Fabric provider.'
    Invoke-NativeCommand -Executable $AzureCliExecutable -Arguments @(
        'login', '--allow-no-subscriptions', '--tenant', $tenantId,
        '--scope', [string]$Configuration.fabricLoginScope, '--only-show-errors', '--output', 'none'
    )
    Invoke-NativeCommand -Executable $AzureCliExecutable -Arguments @(
        'account', 'set', '--subscription', [string]$Configuration.subscription, '--only-show-errors'
    )

    $postLoginResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @('account', 'show', '--only-show-errors', '--output', 'json')
    $postLoginAccount = $postLoginResult.Output | ConvertFrom-Json
    if ([string]$postLoginAccount.tenantId -ne $tenantId) {
        throw 'Scoped Azure CLI login changed the selected tenant.'
    }
    $expectedUserName = if (
        $AzureContextState.Account.PSObject.Properties.Name -contains 'user' -and
        $null -ne $AzureContextState.Account.user -and
        $AzureContextState.Account.user.PSObject.Properties.Name -contains 'name'
    ) { [string]$AzureContextState.Account.user.name } else { '' }
    $postLoginUserName = if (
        $postLoginAccount.PSObject.Properties.Name -contains 'user' -and
        $null -ne $postLoginAccount.user -and
        $postLoginAccount.user.PSObject.Properties.Name -contains 'name'
    ) { [string]$postLoginAccount.user.name } else { '' }
    if (
        -not [string]::IsNullOrWhiteSpace($expectedUserName) -and
        -not $expectedUserName.Equals($postLoginUserName, [System.StringComparison]::OrdinalIgnoreCase)
    ) {
        throw 'Scoped Azure CLI login changed the selected user.'
    }

    $scopeResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments $scopeArguments -AllowFailure
    $fabricResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments $fabricArguments -AllowFailure
    if (
        $scopeResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($scopeResult.Output) -or
        $fabricResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($fabricResult.Output)
    ) {
        throw 'Azure CLI still cannot acquire the required Fabric provider scope and API tokens after scoped login.'
    }
}

function Confirm-FabricTenantPrerequisites {
    if ($FabricTenantPrerequisitesConfirmed) {
        return
    }
    if ($NonInteractive) {
        throw 'Use FabricTenantPrerequisitesConfirmed to attest Fabric API access before a noninteractive teardown plan.'
    }

    Write-Host 'Confirm that the Fabric tenant still permits the signed-in user to manage the foundation workspaces.'
    if ((Read-Host 'Type READY to confirm') -cne 'READY') {
        throw 'Fabric tenant prerequisite confirmation was not provided.'
    }
}

function Set-TeardownOverride {
    $expectedContent = (Get-Content -LiteralPath $teardownOverrideTemplatePath -Raw).Trim()
    if (Test-Path -LiteralPath $teardownOverridePath) {
        $existingContent = (Get-Content -LiteralPath $teardownOverridePath -Raw).Trim()
        if ($existingContent -cne $expectedContent) {
            throw 'infra/teardown_override.tf already exists with unexpected content. Remove or review it before teardown.'
        }
        return
    }

    Copy-Item -LiteralPath $teardownOverrideTemplatePath -Destination $teardownOverridePath
    $script:teardownOverrideCreated = $true
}

function Initialize-TerraformRoot {
    param(
        [string]$Stage,
        [psobject]$Configuration
    )

    $root = Get-TerraformRoot -Stage $Stage
    if ($Stage -eq 'bootstrap') {
        $localStatePath = Join-Path $root 'terraform.tfstate'
        $backendPath = Join-Path $root 'backend.tf'
        if ((Test-Path -LiteralPath $backendPath) -and (Test-Path -LiteralPath $bootstrapBackendBackupPath)) {
            throw 'Bootstrap has both backend.tf and backend.tf.teardown-backup. Resolve the ambiguous backend before teardown.'
        }
        if ((Test-Path -LiteralPath $bootstrapBackendBackupPath) -and -not (Test-Path -LiteralPath $localStatePath)) {
            throw 'A teardown backend backup exists without local bootstrap state. Restore or review it before teardown.'
        }
        if ((Test-Path -LiteralPath $localStatePath) -and (Test-Path -LiteralPath $backendPath)) {
            throw 'Bootstrap has both local state and a remote backend declaration. Resolve the ambiguous state before teardown.'
        }
        if (Test-Path -LiteralPath $localStatePath) {
            Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @("-chdir=$root", 'init', '-reconfigure', '-input=false')
            return
        }
        if (-not (Test-Path -LiteralPath $backendPath)) {
            Copy-Item -LiteralPath (Join-Path $root 'backend.tf.example') -Destination $backendPath
            $script:bootstrapBackendCreated = $true
        }
    }

    $arguments = @("-chdir=$root", 'init', '-reconfigure', '-input=false')
    $arguments += Get-BackendArguments -StateBackend $Configuration.stateBackend
    Invoke-NativeCommand -Executable $TerraformExecutable -Arguments $arguments
}

function Invoke-DestroyPlan {
    param(
        [string]$Stage,
        [psobject]$Configuration,
        [string]$VariablesPath,
        [string]$PlanPath
    )

    Initialize-TerraformRoot -Stage $Stage -Configuration $Configuration
    $root = Get-TerraformRoot -Stage $Stage
    Assert-TerraformStateIdentity -Stage $Stage -Configuration $Configuration -TerraformRoot $root
    Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @(
        "-chdir=$root", 'plan', '-destroy', '-input=false', '-lock-timeout=5m',
        "-var-file=$VariablesPath", "-out=$PlanPath"
    )
}

function Remove-ManagedBootstrapLock {
    param(
        [psobject]$Configuration,
        [string]$VariablesPath,

        [ValidateSet('platform', 'prod')]
        [string]$LockName
    )

    Initialize-TerraformRoot -Stage bootstrap -Configuration $Configuration
    $root = Get-TerraformRoot -Stage bootstrap
    Assert-TerraformStateIdentity -Stage bootstrap -Configuration $Configuration -TerraformRoot $root
    $planPath = Add-TemporaryPath -Path (Join-Path ([System.IO.Path]::GetTempPath()) "fabric-foundation-destroy-$LockName-lock-$([guid]::NewGuid().ToString('N')).tfplan")
    Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @(
        "-chdir=$root", 'plan', '-destroy', '-input=false', '-lock-timeout=5m',
        "-target=azurerm_management_lock.$LockName",
        "-var-file=$VariablesPath", "-out=$planPath"
    )
    Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @("-chdir=$root", 'apply', '-input=false', '-auto-approve', $planPath)
}

function Move-BootstrapStateToLocal {
    param([psobject]$Configuration)

    $root = Get-TerraformRoot -Stage bootstrap
    $localStatePath = Join-Path $root 'terraform.tfstate'
    $backendPath = Join-Path $root 'backend.tf'
    if (Test-Path -LiteralPath $localStatePath) {
        if (Test-Path -LiteralPath $backendPath) {
            throw 'Bootstrap state is ambiguous because local state and backend.tf both exist.'
        }
        Initialize-TerraformRoot -Stage bootstrap -Configuration $Configuration
        return
    }

    Initialize-TerraformRoot -Stage bootstrap -Configuration $Configuration
    $etagResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @(
        'storage', 'blob', 'show', '--auth-mode', 'login',
        '--account-name', [string]$Configuration.stateBackend.storageAccountName,
        '--container-name', [string]$Configuration.stateBackend.containerName,
        '--name', [string]$Configuration.stateBackend.key,
        '--query', 'properties.etag', '--output', 'tsv', '--only-show-errors'
    )
    $etag = $etagResult.Output.Trim()
    if ([string]::IsNullOrWhiteSpace($etag)) {
        throw 'Unable to read the bootstrap state Blob ETag; refusing state migration.'
    }

    $remoteStateResult = Get-NativeCommandOutput -Executable $TerraformExecutable -Arguments @("-chdir=$root", 'state', 'pull')
    try {
        $remoteState = $remoteStateResult.Output | ConvertFrom-Json -Depth 100
    }
    catch {
        throw 'Remote bootstrap state is invalid; refusing state migration.'
    }
    if (
        $remoteState.PSObject.Properties.Name -notcontains 'lineage' -or [string]::IsNullOrWhiteSpace([string]$remoteState.lineage) -or
        $remoteState.PSObject.Properties.Name -notcontains 'serial'
    ) {
        throw 'Remote bootstrap state has no lineage or serial; refusing state migration.'
    }

    $encoding = [System.Text.UTF8Encoding]::new($false)
    $stateBytes = $encoding.GetBytes($remoteStateResult.Output)
    $stream = [System.IO.File]::Open($localStatePath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $stream.Write($stateBytes, 0, $stateBytes.Length)
    }
    finally {
        $stream.Dispose()
    }

    if (Test-Path -LiteralPath $bootstrapBackendBackupPath) {
        throw 'infra/backend.tf.teardown-backup already exists. Resolve the retained backend before state migration.'
    }
    try {
        Move-Item -LiteralPath $backendPath -Destination $bootstrapBackendBackupPath
    }
    catch {
        Remove-Item -LiteralPath $localStatePath -Force -ErrorAction SilentlyContinue
        throw 'Unable to disable the remote backend safely; the local state copy was removed and remote state remains authoritative.'
    }
    try {
        Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @("-chdir=$root", 'init', '-reconfigure', '-input=false')
        $localStateResult = Get-NativeCommandOutput -Executable $TerraformExecutable -Arguments @("-chdir=$root", 'state', 'pull')
        $localState = $localStateResult.Output | ConvertFrom-Json -Depth 100
        if (
            [string]$localState.lineage -cne [string]$remoteState.lineage -or
            [long]$localState.serial -ne [long]$remoteState.serial
        ) {
            throw 'Local bootstrap state does not match the remote lineage and serial.'
        }

        $deleteResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @(
            'storage', 'blob', 'delete', '--auth-mode', 'login',
            '--account-name', [string]$Configuration.stateBackend.storageAccountName,
            '--container-name', [string]$Configuration.stateBackend.containerName,
            '--name', [string]$Configuration.stateBackend.key,
            '--if-match', $etag, '--output', 'none', '--only-show-errors'
        ) -AllowFailure
        if ($deleteResult.ExitCode -ne 0) {
            throw 'The remote state Blob changed or could not be deleted conditionally.'
        }
    }
    catch {
        $migrationError = $_.Exception.Message
        if (Test-Path -LiteralPath $bootstrapBackendBackupPath) {
            try {
                if (Test-Path -LiteralPath $backendPath) {
                    throw 'backend.tf already exists and blocks restoration.'
                }
                Move-Item -LiteralPath $bootstrapBackendBackupPath -Destination $backendPath -Force
                if (-not (Test-Path -LiteralPath $backendPath -PathType Leaf)) {
                    throw 'backend.tf was not restored as a file.'
                }
            }
            catch {
                $script:backendRollbackUnresolved = $true
                throw 'Remote bootstrap state remains authoritative, but backend.tf could not be restored. Preserve both infra/terraform.tfstate and infra/backend.tf.teardown-backup, restore the backend file manually, then remove the local duplicate only after reconnecting to remote state.'
            }
            Get-ChildItem -Path $root -Filter 'terraform.tfstate*' -File -ErrorAction SilentlyContinue | Remove-Item -Force
            try {
                $arguments = @("-chdir=$root", 'init', '-reconfigure', '-input=false')
                $arguments += Get-BackendArguments -StateBackend $Configuration.stateBackend
                Invoke-NativeCommand -Executable $TerraformExecutable -Arguments $arguments
            }
            catch {
                Write-Warning 'Unable to reconnect Terraform to remote bootstrap state automatically.'
            }
        }
        else {
            $script:backendRollbackUnresolved = $true
            throw 'Remote bootstrap state remains authoritative, but the backend backup is missing. Preserve infra/terraform.tfstate and reconstruct backend.tf before continuing.'
        }
        throw "Bootstrap state migration was rolled back before bootstrap resource destruction: $migrationError"
    }

    Write-Host 'Bootstrap state moved to a verified local copy and removed from the remote backend.'
}

function Assert-NoManagedBootstrapState {
    $root = Get-TerraformRoot -Stage bootstrap
    $stateList = Get-NativeCommandOutput -Executable $TerraformExecutable -Arguments @("-chdir=$root", 'state', 'list')
    $managedAddresses = @($stateList.Output -split "`n" | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_) -and $_ -notmatch '^data\.'
        })
    if ($managedAddresses.Count -gt 0) {
        throw 'Terraform still reports managed bootstrap resources; local configuration was retained for recovery.'
    }
}

function Remove-GeneratedLocalConfiguration {
    foreach ($stage in @('bootstrap', 'dev', 'prod')) {
        $defaultVariablesPath = Join-Path $deploymentDirectory "$stage.local.json"
        Remove-Item -LiteralPath $defaultVariablesPath -Force -ErrorAction SilentlyContinue
    }

    if (-not $preserveBootstrapBackend) {
        Remove-Item -LiteralPath $bootstrapBackendPath -Force -ErrorAction SilentlyContinue
    }
    foreach ($root in @(
            (Join-Path $repoRoot 'infra'),
            (Join-Path $repoRoot 'infra/environments/dev'),
            (Join-Path $repoRoot 'infra/environments/prod')
        )) {
        Get-ChildItem -Path $root -Filter 'terraform.tfstate*' -File -ErrorAction SilentlyContinue | Remove-Item -Force
    }
    Get-ChildItem -Path (Join-Path $repoRoot 'infra') -Directory -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq '.terraform' } |
        Remove-Item -Recurse -Force
}

function Complete-BackendFileCleanup {
    if ($preserveBootstrapBackend -and (Test-Path -LiteralPath $bootstrapBackendBackupPath)) {
        Move-Item -LiteralPath $bootstrapBackendBackupPath -Destination $bootstrapBackendPath -Force
        return
    }
    Remove-Item -LiteralPath $bootstrapBackendBackupPath -Force -ErrorAction SilentlyContinue
}

if ($NonInteractive -and -not $PlanOnly) {
    throw 'NonInteractive can be used only with PlanOnly. Teardown apply always requires interactive confirmations.'
}

$variablesPaths = @{
    bootstrap = Get-VariablesPath -Stage bootstrap -ExplicitPath $BootstrapVariablesFile
    dev       = Get-VariablesPath -Stage dev -ExplicitPath $DevVariablesFile
    prod      = Get-VariablesPath -Stage prod -ExplicitPath $ProdVariablesFile
}
$configurations = @{}
foreach ($stage in @('bootstrap', 'dev', 'prod')) {
    & $deploymentScript -Stage $stage -VariablesFile $variablesPaths[$stage] -NonInteractive -ValidateVariablesOnly
    $configurations[$stage] = Get-Content -LiteralPath $variablesPaths[$stage] -Raw | ConvertFrom-Json -Depth 20
}
Assert-ConfigurationConsistency -Configurations $configurations

Ensure-CommandPrerequisites
Assert-AzureCliAuthenticationIsolation
$providerEnvironmentState = $null
$azureContextState = $null

try {
    $providerEnvironmentState = Set-AzureCliProviderEnvironment
    $azureContextState = Ensure-AzureContext -Configuration $configurations.bootstrap

    $registration = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @(
        'provider', 'show', '--namespace', 'Microsoft.Fabric', '--query', 'registrationState',
        '--output', 'tsv', '--only-show-errors'
    ) -AllowFailure
    if ($registration.ExitCode -ne 0 -or $registration.Output.Trim() -ne 'Registered') {
        throw 'Microsoft.Fabric is not registered in the selected subscription.'
    }

    foreach ($stage in @('dev', 'prod')) {
        Ensure-FabricApiAccess -Configuration $configurations[$stage] -AzureContextState $azureContextState
    }
    Confirm-FabricTenantPrerequisites
    Set-TeardownOverride

    $terraformVariables = @{}
    foreach ($stage in @('bootstrap', 'dev', 'prod')) {
        $terraformVariables[$stage] = New-TerraformVariablesFile -Stage $stage -Configuration $configurations[$stage]
    }

    foreach ($stage in @('prod', 'dev', 'bootstrap')) {
        $planPath = Add-TemporaryPath -Path (Join-Path ([System.IO.Path]::GetTempPath()) "fabric-foundation-destroy-$stage-$([guid]::NewGuid().ToString('N')).tfplan")
        Write-Host "Planning $stage teardown..."
        Invoke-DestroyPlan -Stage $stage -Configuration $configurations[$stage] -VariablesPath $terraformVariables[$stage] -PlanPath $planPath
    }

    if ($PlanOnly) {
        Write-Host 'Teardown plans completed in reverse dependency order. No resources or local configuration were changed.'
        return
    }

    $suffix = [string]$configurations.bootstrap.resourceSuffix
    Write-Host 'This removes both Fabric workspaces and capacities, then all Terraform-managed bootstrap resources and remote state.'
    if ((Read-Host "Type TEARDOWN $suffix to continue") -cne "TEARDOWN $suffix") {
        Write-Host 'Teardown cancelled. No resources were changed.'
        return
    }

    Remove-ManagedBootstrapLock -Configuration $configurations.bootstrap -VariablesPath $terraformVariables.bootstrap -LockName prod
    foreach ($stage in @('prod', 'dev')) {
        $executionPlanPath = Add-TemporaryPath -Path (Join-Path ([System.IO.Path]::GetTempPath()) "fabric-foundation-destroy-$stage-execution-$([guid]::NewGuid().ToString('N')).tfplan")
        Write-Host "Refreshing the $stage destroy plan immediately before apply..."
        Invoke-DestroyPlan -Stage $stage -Configuration $configurations[$stage] -VariablesPath $terraformVariables[$stage] -PlanPath $executionPlanPath
        $root = Get-TerraformRoot -Stage $stage
        Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @("-chdir=$root", 'apply', '-input=false', '-auto-approve', $executionPlanPath)
        Write-Host "$stage environment destroyed."
    }

    if ((Read-Host "Type DESTROY BOOTSTRAP $suffix to remove the state account and platform resources") -cne "DESTROY BOOTSTRAP $suffix") {
        Write-Warning 'Bootstrap teardown paused. Environment resources are gone, but the platform lock and remote bootstrap state remain intact.'
        return
    }

    Remove-ManagedBootstrapLock -Configuration $configurations.bootstrap -VariablesPath $terraformVariables.bootstrap -LockName platform
    Move-BootstrapStateToLocal -Configuration $configurations.bootstrap

    $bootstrapPlanPath = Add-TemporaryPath -Path (Join-Path ([System.IO.Path]::GetTempPath()) "fabric-foundation-destroy-bootstrap-final-$([guid]::NewGuid().ToString('N')).tfplan")
    Write-Host 'Planning final bootstrap teardown from verified local state...'
    Invoke-DestroyPlan -Stage bootstrap -Configuration $configurations.bootstrap -VariablesPath $terraformVariables.bootstrap -PlanPath $bootstrapPlanPath
    $bootstrapRoot = Get-TerraformRoot -Stage bootstrap
    Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @("-chdir=$bootstrapRoot", 'apply', '-input=false', '-auto-approve', $bootstrapPlanPath)
    Assert-NoManagedBootstrapState
    Complete-BackendFileCleanup
    Remove-GeneratedLocalConfiguration
    $teardownCompleted = $true

    Write-Host 'Fabric foundation teardown completed and generated local configuration was removed.'
    Write-Host 'Manual Fabric tenant settings, Entra groups/app registrations, GitHub environments/secrets, and provider registration were not changed.'
}
finally {
    foreach ($path in $temporaryPaths) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    if ($teardownOverrideCreated -and (Test-Path -LiteralPath $teardownOverridePath)) {
        $expectedContent = (Get-Content -LiteralPath $teardownOverrideTemplatePath -Raw).Trim()
        $existingContent = (Get-Content -LiteralPath $teardownOverridePath -Raw).Trim()
        if ($existingContent -ceq $expectedContent) {
            Remove-Item -LiteralPath $teardownOverridePath -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $teardownCompleted -and $bootstrapBackendCreated) {
        $localStatePath = Join-Path $repoRoot 'infra/terraform.tfstate'
        if (-not (Test-Path -LiteralPath $localStatePath)) {
            Remove-Item -LiteralPath (Join-Path $repoRoot 'infra/backend.tf') -Force -ErrorAction SilentlyContinue
        }
    }
    if (
        -not $teardownCompleted -and -not $preserveBootstrapBackend -and -not $backendRollbackUnresolved -and
        (Test-Path -LiteralPath (Join-Path $repoRoot 'infra/terraform.tfstate'))
    ) {
        Remove-Item -LiteralPath $bootstrapBackendBackupPath -Force -ErrorAction SilentlyContinue
    }
    if ($originalSubscriptionIdForRestore) {
        Restore-AzureContext -OriginalSubscriptionId $originalSubscriptionIdForRestore
    }
    if ($providerEnvironmentState) {
        Restore-ProviderEnvironment -OriginalValues $providerEnvironmentState
    }
}