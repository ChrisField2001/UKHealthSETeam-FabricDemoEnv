[CmdletBinding()]
param(
    [ValidateSet('bootstrap', 'dev', 'prod')]
    [string]$Stage,

    [string]$VariablesFile,

    [switch]$PlanOnly,

    [switch]$NonInteractive,

    [switch]$ValidateVariablesOnly,

    [switch]$FabricTenantPrerequisitesConfirmed,

    [string]$TerraformExecutable = 'terraform',

    [string]$AzureCliExecutable = 'az'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$repoRoot = Split-Path -Parent $PSScriptRoot
$deploymentDirectory = Join-Path $repoRoot 'deployment'
$supportedCapacitySkus = @('F2', 'F4', 'F8', 'F16', 'F32', 'F64', 'F128', 'F256', 'F512', 'F1024', 'F2048')
$forbiddenConfigurationFields = [regex]::new(
    '^(?:password|passwd|clientSecret|accessToken|refreshToken|privateKey|accountKey|sharedKey|sasToken|connectionString|credential)$',
    [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
)
$guidPattern = '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[1-5][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}$'
$emailPattern = '^[^@\s]+@[^@\s]+\.[^@\s]+$'
$fabricLoginScopePattern = '^api://[A-Za-z0-9._~-]+(?:/[A-Za-z0-9._~-]+)*/\.default$'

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

function Set-ObjectProperty {
    param(
        [Parameter(Mandatory)]
        [psobject]$InputObject,

        [Parameter(Mandatory)]
        [string]$Name,

        $Value
    )

    if ($InputObject.PSObject.Properties.Name -contains $Name) {
        $InputObject.$Name = $Value
    }
    else {
        $InputObject | Add-Member -MemberType NoteProperty -Name $Name -Value $Value
    }
}

function Get-OrCreateObjectProperty {
    param(
        [Parameter(Mandatory)]
        [psobject]$InputObject,

        [Parameter(Mandatory)]
        [string]$Name
    )

    if ($InputObject.PSObject.Properties.Name -notcontains $Name -or $null -eq $InputObject.$Name) {
        Set-ObjectProperty -InputObject $InputObject -Name $Name -Value ([pscustomobject]@{})
    }

    return $InputObject.$Name
}

function Test-MissingValue {
    param($Value)

    if ($null -eq $Value) {
        return $true
    }

    if ($Value -is [string]) {
        return [string]::IsNullOrWhiteSpace($Value) -or $Value.StartsWith('replace-with-', [System.StringComparison]::OrdinalIgnoreCase)
    }

    return $false
}

function Resolve-RequiredString {
    param(
        [Parameter(Mandatory)]
        [psobject]$InputObject,

        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [string]$Prompt,

        [Parameter(Mandatory)]
        [scriptblock]$Validator,

        [Parameter(Mandatory)]
        [string]$ValidationMessage
    )

    $currentValue = if ($InputObject.PSObject.Properties.Name -contains $Name) { [string]$InputObject.$Name } else { '' }
    while (Test-MissingValue -Value $currentValue) {
        if ($NonInteractive) {
            throw "$Name is required in the deployment variables file."
        }

        $currentValue = Read-Host $Prompt
    }

    if (-not (& $Validator $currentValue)) {
        throw $ValidationMessage
    }

    Set-ObjectProperty -InputObject $InputObject -Name $Name -Value $currentValue.Trim()
    return $currentValue.Trim()
}

function Assert-NoCredentialFields {
    param(
        $InputObject,
        [string]$Path = 'root'
    )

    if ($null -eq $InputObject) {
        return
    }

    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [string] -and $InputObject -isnot [pscustomobject]) {
        $index = 0
        foreach ($item in $InputObject) {
            Assert-NoCredentialFields -InputObject $item -Path "$Path[$index]"
            $index++
        }
        return
    }

    if ($InputObject -is [pscustomobject]) {
        foreach ($property in $InputObject.PSObject.Properties) {
            if ($forbiddenConfigurationFields.IsMatch($property.Name)) {
                throw "Credential field '$($property.Name)' is prohibited in deployment variables. Use Azure CLI or OIDC authentication."
            }
            Assert-NoCredentialFields -InputObject $property.Value -Path "$Path.$($property.Name)"
        }
    }
}

function Assert-AllowedProperties {
    param(
        [Parameter(Mandatory)]
        [psobject]$InputObject,

        [Parameter(Mandatory)]
        [string[]]$AllowedProperties,

        [Parameter(Mandatory)]
        [string]$Path
    )

    $unexpectedProperties = @($InputObject.PSObject.Properties.Name | Where-Object { $_ -notin $AllowedProperties })
    if ($unexpectedProperties.Count -gt 0) {
        throw "Unexpected properties in $Path deployment variables: $($unexpectedProperties -join ', ')."
    }
}

function Assert-VariablesFileIsPrivate {
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $repoPath = [System.IO.Path]::GetFullPath($repoRoot + [System.IO.Path]::DirectorySeparatorChar)
    if (-not $fullPath.StartsWith($repoPath, [System.StringComparison]::OrdinalIgnoreCase)) {
        return
    }

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $fullPath).Replace('\', '/')
    & git -C $repoRoot check-ignore --quiet -- $relativePath
    if ($LASTEXITCODE -ne 0) {
        throw "Variables file '$relativePath' is inside the repository but is not ignored. Use deployment/$Stage.local.json or a path outside the repository."
    }
}

function Save-Configuration {
    param(
        [Parameter(Mandatory)]
        [psobject]$Configuration,

        [Parameter(Mandatory)]
        [string]$Path
    )

    Assert-VariablesFileIsPrivate -Path $Path
    $json = $Configuration | ConvertTo-Json -Depth 20
    Set-Content -LiteralPath $Path -Value $json -Encoding utf8NoBOM
}

function Get-StageSelection {
    if ($Stage) {
        return $Stage
    }

    if ($NonInteractive) {
        throw 'Stage is required when NonInteractive is used.'
    }

    Write-Host 'Select a Terraform deployment stage:'
    Write-Host '  1. bootstrap'
    Write-Host '  2. dev'
    Write-Host '  3. prod'
    $selection = Read-Host 'Enter 1, 2, or 3'
    $selectedValue = switch ($selection) {
        '1' { 'bootstrap' }
        '2' { 'dev' }
        '3' { 'prod' }
        default { throw 'Invalid deployment stage selection.' }
    }
    return $selectedValue
}

function Get-Configuration {
    param(
        [Parameter(Mandatory)]
        [string]$SelectedStage
    )

    $path = if ($VariablesFile) {
        [System.IO.Path]::GetFullPath($VariablesFile)
    }
    else {
        Join-Path $deploymentDirectory "$SelectedStage.local.json"
    }

    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        if ($NonInteractive) {
            throw "Variables file not found: $path"
        }

        $templatePath = Join-Path $deploymentDirectory "$SelectedStage.example.json"
        Copy-Item -LiteralPath $templatePath -Destination $path
        Write-Host "Created ignored deployment variables file: $path"
    }

    Assert-VariablesFileIsPrivate -Path $path
    try {
        $configuration = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -Depth 20
    }
    catch {
        throw "Variables file is not valid JSON: $path"
    }

    Assert-NoCredentialFields -InputObject $configuration
    return [pscustomobject]@{
        Path          = $path
        Configuration = $configuration
    }
}

function Complete-CommonConfiguration {
    param(
        [Parameter(Mandatory)]
        [psobject]$Configuration
    )

    if ($Configuration.PSObject.Properties.Name -notcontains 'schemaVersion' -or [int]$Configuration.schemaVersion -ne 1) {
        throw 'schemaVersion must be 1.'
    }

    Resolve-RequiredString -InputObject $Configuration -Name 'subscription' -Prompt 'Azure subscription name or ID' -Validator {
        param($value) -not [string]::IsNullOrWhiteSpace($value)
    } -ValidationMessage 'subscription cannot be empty.' | Out-Null

    Resolve-RequiredString -InputObject $Configuration -Name 'resourceSuffix' -Prompt 'Unique resource suffix (4-6 lowercase letters or digits)' -Validator {
        param($value) $value -match '^[a-z0-9]{4,6}$'
    } -ValidationMessage 'resourceSuffix must contain 4-6 lowercase letters or digits.' | Out-Null

    Resolve-RequiredString -InputObject $Configuration -Name 'owner' -Prompt 'Accountable team or role (not a person or email address)' -Validator {
        param($value) $value -notmatch '@' -and $value -notmatch $guidPattern
    } -ValidationMessage 'owner must be a team or role and cannot be an email address or GUID.' | Out-Null

    Resolve-RequiredString -InputObject $Configuration -Name 'costCenter' -Prompt 'Cost center or allocation label' -Validator {
        param($value) $value -notmatch '@' -and $value -notmatch $guidPattern
    } -ValidationMessage 'costCenter cannot be an email address or GUID.' | Out-Null
}

function Complete-BootstrapConfiguration {
    param(
        [Parameter(Mandatory)]
        [psobject]$Configuration
    )

    Assert-AllowedProperties -InputObject $Configuration -AllowedProperties @(
        'schemaVersion', 'subscription', 'location', 'resourceSuffix', 'owner', 'costCenter',
        'githubRepository', 'budgets', 'enableDeleteLocks', 'stateBackend'
    ) -Path 'bootstrap'
    Complete-CommonConfiguration -Configuration $Configuration
    if ($Configuration.PSObject.Properties.Name -notcontains 'location' -or (Test-MissingValue -Value $Configuration.location)) {
        Set-ObjectProperty -InputObject $Configuration -Name 'location' -Value 'uksouth'
    }
    if ($Configuration.location -ne 'uksouth') {
        throw 'The current foundation supports UK South only.'
    }

    Resolve-RequiredString -InputObject $Configuration -Name 'githubRepository' -Prompt 'GitHub repository (owner/repository)' -Validator {
        param($value) $value -match '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
    } -ValidationMessage 'githubRepository must use owner/repository form.' | Out-Null

    $budgets = Get-OrCreateObjectProperty -InputObject $Configuration -Name 'budgets'
    Assert-AllowedProperties -InputObject $budgets -AllowedProperties @('devAmount', 'prodAmount', 'startDate', 'contactEmails') -Path 'bootstrap.budgets'
    foreach ($amountName in @('devAmount', 'prodAmount')) {
        if ($budgets.PSObject.Properties.Name -notcontains $amountName) {
            Set-ObjectProperty -InputObject $budgets -Name $amountName -Value 0
        }
        if ([decimal]$budgets.$amountName -lt 0) {
            throw "$amountName cannot be negative."
        }
    }
    if ($budgets.PSObject.Properties.Name -notcontains 'contactEmails' -or $null -eq $budgets.contactEmails) {
        Set-ObjectProperty -InputObject $budgets -Name 'contactEmails' -Value @()
    }
    if ($budgets.PSObject.Properties.Name -notcontains 'startDate') {
        Set-ObjectProperty -InputObject $budgets -Name 'startDate' -Value $null
    }

    $budgetEnabled = [decimal]$budgets.devAmount -gt 0 -or [decimal]$budgets.prodAmount -gt 0
    if ($budgetEnabled) {
        Resolve-RequiredString -InputObject $budgets -Name 'startDate' -Prompt 'Budget start date (first day of month, YYYY-MM-01T00:00:00Z)' -Validator {
            param($value) $value -match '^[0-9]{4}-[0-9]{2}-01T00:00:00Z$'
        } -ValidationMessage 'Budget startDate must be the first day of a month in RFC3339 format.' | Out-Null

        if (@($budgets.contactEmails).Count -eq 0) {
            if ($NonInteractive) {
                throw 'At least one budget contact email is required when a budget is enabled.'
            }
            $enteredEmails = Read-Host 'Budget contact email addresses, comma-separated'
            Set-ObjectProperty -InputObject $budgets -Name 'contactEmails' -Value @($enteredEmails -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        foreach ($contactEmail in @($budgets.contactEmails)) {
            if ($contactEmail -notmatch $emailPattern) {
                throw 'A budget contact email is invalid.'
            }
        }
    }

    if ($Configuration.PSObject.Properties.Name -notcontains 'enableDeleteLocks') {
        Set-ObjectProperty -InputObject $Configuration -Name 'enableDeleteLocks' -Value $true
    }
    $stateBackend = Get-OrCreateObjectProperty -InputObject $Configuration -Name 'stateBackend'
    Assert-AllowedProperties -InputObject $stateBackend -AllowedProperties @('resourceGroupName', 'storageAccountName', 'containerName', 'key') -Path 'bootstrap.stateBackend'
    if ($stateBackend.PSObject.Properties.Name -notcontains 'containerName' -or (Test-MissingValue -Value $stateBackend.containerName)) {
        Set-ObjectProperty -InputObject $stateBackend -Name 'containerName' -Value 'tfstate'
    }
    if ($stateBackend.PSObject.Properties.Name -notcontains 'key' -or (Test-MissingValue -Value $stateBackend.key)) {
        Set-ObjectProperty -InputObject $stateBackend -Name 'key' -Value 'bootstrap.tfstate'
    }
    if (Test-BackendIsPopulated -StateBackend $stateBackend) {
        Assert-BackendConfiguration -StateBackend $stateBackend -ExpectedKey 'bootstrap.tfstate'
    }
}

function Assert-ValidGuid {
    param(
        [string]$Value,
        [string]$Name,
        [switch]$Optional
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        if ($Optional) {
            return
        }
        throw "$Name is required."
    }
    if ($Value -notmatch $guidPattern) {
        throw "$Name must be a valid GUID."
    }
}

function Assert-BackendConfiguration {
    param(
        [Parameter(Mandatory)]
        [psobject]$StateBackend,

        [Parameter(Mandatory)]
        [string]$ExpectedKey
    )

    foreach ($propertyName in @('resourceGroupName', 'storageAccountName', 'containerName', 'key')) {
        if ($StateBackend.PSObject.Properties.Name -notcontains $propertyName -or (Test-MissingValue -Value $StateBackend.$propertyName)) {
            throw "stateBackend.$propertyName is required. Run bootstrap apply first or populate the variables file."
        }
    }
    if ($StateBackend.containerName -ne 'tfstate') {
        throw 'stateBackend.containerName must be tfstate for this foundation.'
    }
    if ($StateBackend.key -ne $ExpectedKey) {
        throw "stateBackend.key must be $ExpectedKey for this stage."
    }
}

function Complete-EnvironmentConfiguration {
    param(
        [Parameter(Mandatory)]
        [psobject]$Configuration,

        [Parameter(Mandatory)]
        [string]$SelectedStage
    )

    Assert-AllowedProperties -InputObject $Configuration -AllowedProperties @(
        'schemaVersion', 'subscription', 'resourceSuffix', 'owner', 'costCenter', 'capacitySku',
        'fabricLoginScope', 'additionalCapacityAdministrators', 'workspaceGroups', 'stateBackend'
    ) -Path $SelectedStage
    Complete-CommonConfiguration -Configuration $Configuration
    if ($Configuration.PSObject.Properties.Name -notcontains 'capacitySku' -or (Test-MissingValue -Value $Configuration.capacitySku)) {
        Set-ObjectProperty -InputObject $Configuration -Name 'capacitySku' -Value 'F2'
    }
    if ($Configuration.capacitySku -notin $supportedCapacitySkus) {
        throw "capacitySku must be one of: $($supportedCapacitySkus -join ', ')."
    }
    Resolve-RequiredString -InputObject $Configuration -Name 'fabricLoginScope' -Prompt 'Fabric provider login scope (api://<application-id-uri>/.default)' -Validator {
        param($value) $value -match $fabricLoginScopePattern
    } -ValidationMessage 'fabricLoginScope must use api://<application-id-uri>/.default format.' | Out-Null

    if ($Configuration.PSObject.Properties.Name -notcontains 'additionalCapacityAdministrators' -or $null -eq $Configuration.additionalCapacityAdministrators) {
        Set-ObjectProperty -InputObject $Configuration -Name 'additionalCapacityAdministrators' -Value @()
    }
    foreach ($administrator in @($Configuration.additionalCapacityAdministrators)) {
        if ($administrator -notmatch $guidPattern -and $administrator -notmatch $emailPattern) {
            throw 'Each additional capacity administrator must be an Entra object ID or user principal name.'
        }
    }

    $workspaceGroups = Get-OrCreateObjectProperty -InputObject $Configuration -Name 'workspaceGroups'
    Assert-AllowedProperties -InputObject $workspaceGroups -AllowedProperties @('admin', 'contributor', 'viewer') -Path "$SelectedStage.workspaceGroups"
    Resolve-RequiredString -InputObject $workspaceGroups -Name 'admin' -Prompt "$SelectedStage workspace Admin group object ID" -Validator {
        param($value) $value -match $guidPattern
    } -ValidationMessage 'workspaceGroups.admin must be a valid Entra group object ID.' | Out-Null

    foreach ($optionalGroup in @('contributor', 'viewer')) {
        if ($workspaceGroups.PSObject.Properties.Name -notcontains $optionalGroup) {
            Set-ObjectProperty -InputObject $workspaceGroups -Name $optionalGroup -Value ''
        }
        Assert-ValidGuid -Value ([string]$workspaceGroups.$optionalGroup) -Name "workspaceGroups.$optionalGroup" -Optional
    }

    $stateBackend = Get-OrCreateObjectProperty -InputObject $Configuration -Name 'stateBackend'
    Assert-AllowedProperties -InputObject $stateBackend -AllowedProperties @('resourceGroupName', 'storageAccountName', 'containerName', 'key') -Path "$SelectedStage.stateBackend"
    if ($stateBackend.PSObject.Properties.Name -notcontains 'key' -or (Test-MissingValue -Value $stateBackend.key)) {
        Set-ObjectProperty -InputObject $stateBackend -Name 'key' -Value "$SelectedStage.tfstate"
    }
    Assert-BackendConfiguration -StateBackend $stateBackend -ExpectedKey "$SelectedStage.tfstate"
}

function Ensure-CommandPrerequisites {
    foreach ($commandName in @($TerraformExecutable, $AzureCliExecutable, 'git')) {
        if (-not (Get-Command $commandName -ErrorAction SilentlyContinue)) {
            throw "$commandName is required but was not found on PATH."
        }
    }
}

function Assert-AzureCliAuthenticationIsolation {
    $authenticationVariablePattern = '^(?:ARM_|FABRIC_|AZURE_(?:ACCESS|CLIENT|TENANT|SUBSCRIPTION|FEDERATED_TOKEN)|ACTIONS_ID_TOKEN|SYSTEM_ACCESS|SYSTEM_OIDC)'
    $conflictingVariables = @(Get-ChildItem Env: | Where-Object {
            $_.Name -match $authenticationVariablePattern -and -not [string]::IsNullOrWhiteSpace($_.Value)
        } | Select-Object -ExpandProperty Name)

    if ($conflictingVariables.Count -gt 0) {
        throw "The interactive wrapper requires Azure CLI authentication, but conflicting environment variables are set: $($conflictingVariables -join ', '). Start a clean shell or unset them."
    }
}

function Set-AzureCliProviderEnvironment {
    $values = @{
        ARM_USE_CLI              = 'true'
        FABRIC_USE_CLI           = 'true'
        ARM_STORAGE_USE_AZUREAD  = 'true'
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
    param(
        [Parameter(Mandatory)]
        [psobject]$Configuration
    )

    $accountResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @('account', 'show', '--only-show-errors', '--output', 'json') -AllowFailure
    $originalSubscriptionId = $null
    if ($accountResult.ExitCode -eq 0) {
        $originalSubscriptionId = [string](($accountResult.Output | ConvertFrom-Json).id)
    }
    if ($accountResult.ExitCode -ne 0) {
        if ($NonInteractive) {
            throw 'Azure CLI is not signed in.'
        }
        $loginConfirmation = Read-Host 'Azure CLI is not signed in. Run az login now? (y/N)'
        if ($loginConfirmation -notmatch '^(?i)y(?:es)?$') {
            throw 'Azure CLI sign-in is required.'
        }
        Invoke-NativeCommand -Executable $AzureCliExecutable -Arguments @('login', '--only-show-errors')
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
        [Parameter(Mandatory)]
        [string]$SelectedStage,

        [Parameter(Mandatory)]
        [psobject]$Configuration,

        [Parameter(Mandatory)]
        [psobject]$AzureContextState
    )

    if ($SelectedStage -eq 'bootstrap') {
        return
    }

    $tenantId = [string]$AzureContextState.Account.tenantId
    $scopeTokenArguments = @(
        'account', 'get-access-token', '--scope', [string]$Configuration.fabricLoginScope,
        '--tenant', $tenantId, '--query', 'expiresOn', '--output', 'tsv', '--only-show-errors'
    )
    $fabricTokenArguments = @(
        'account', 'get-access-token', '--resource', 'https://api.fabric.microsoft.com',
        '--tenant', $tenantId, '--query', 'expiresOn', '--output', 'tsv', '--only-show-errors'
    )
    $scopeTokenResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments $scopeTokenArguments -AllowFailure
    $fabricTokenResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments $fabricTokenArguments -AllowFailure
    $scopeTokenAvailable = $scopeTokenResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($scopeTokenResult.Output)
    $fabricTokenAvailable = $fabricTokenResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($fabricTokenResult.Output)
    if ($scopeTokenAvailable -and $fabricTokenAvailable) {
        return
    }

    if ($NonInteractive) {
        throw 'Azure CLI cannot acquire the required Fabric provider scope and API tokens. Complete the user-context app registration and scoped Azure CLI login before running noninteractively.'
    }

    Write-Host 'Azure CLI needs a user-context token for the Microsoft Fabric provider.'
    Invoke-NativeCommand -Executable $AzureCliExecutable -Arguments @(
        'login', '--allow-no-subscriptions', '--tenant', $tenantId,
        '--scope', [string]$Configuration.fabricLoginScope, '--only-show-errors', '--output', 'none'
    )
    Invoke-NativeCommand -Executable $AzureCliExecutable -Arguments @(
        'account', 'set', '--subscription', [string]$Configuration.subscription, '--only-show-errors'
    )
    $postLoginAccountResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @(
        'account', 'show', '--only-show-errors', '--output', 'json'
    )
    $postLoginAccount = $postLoginAccountResult.Output | ConvertFrom-Json
    if ([string]$postLoginAccount.tenantId -ne $tenantId) {
        throw 'Scoped Azure CLI login changed the selected tenant. Sign in to the expected tenant and retry.'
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
        throw 'Scoped Azure CLI login changed the selected user. Sign in with the original user and retry.'
    }

    $scopeTokenResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments $scopeTokenArguments -AllowFailure
    $fabricTokenResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments $fabricTokenArguments -AllowFailure
    if (
        $scopeTokenResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($scopeTokenResult.Output) -or
        $fabricTokenResult.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($fabricTokenResult.Output)
    ) {
        throw 'Azure CLI still cannot acquire the required Fabric provider scope and API tokens after scoped login. Verify delegated permissions, consent, exposed scope, and Azure CLI preauthorization.'
    }
}

function Ensure-FabricProviderRegistration {
    param(
        [Parameter(Mandatory)]
        [string]$SelectedStage
    )

    $registration = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @('provider', 'show', '--namespace', 'Microsoft.Fabric', '--query', 'registrationState', '--output', 'tsv', '--only-show-errors') -AllowFailure
    if ($registration.ExitCode -eq 0 -and $registration.Output.Trim() -eq 'Registered') {
        return
    }

    if ($SelectedStage -ne 'bootstrap') {
        throw 'Microsoft.Fabric is not registered in the selected subscription. Run bootstrap with an authorized operator first.'
    }
    if ($NonInteractive) {
        throw 'Microsoft.Fabric registration is required and cannot be confirmed noninteractively.'
    }

    $registrationConfirmation = Read-Host 'Register the Microsoft.Fabric resource provider now? (y/N)'
    if ($registrationConfirmation -notmatch '^(?i)y(?:es)?$') {
        throw 'Microsoft.Fabric resource provider registration is required.'
    }
    Invoke-NativeCommand -Executable $AzureCliExecutable -Arguments @('provider', 'register', '--namespace', 'Microsoft.Fabric', '--wait', '--only-show-errors')
}

function Confirm-FabricTenantPrerequisites {
    param([string]$SelectedStage)

    if ($SelectedStage -eq 'bootstrap') {
        return
    }
    if ($FabricTenantPrerequisitesConfirmed) {
        return
    }
    if ($NonInteractive) {
        throw 'Use FabricTenantPrerequisitesConfirmed to attest the required Fabric tenant settings before a noninteractive environment plan.'
    }

    Write-Host 'Before continuing, confirm that the Fabric tenant permits the deployment identity to call public APIs and create workspaces.'
    $confirmation = Read-Host 'Type READY to confirm'
    if ($confirmation -cne 'READY') {
        throw 'Fabric tenant prerequisite confirmation was not provided.'
    }
}

function New-TerraformVariablesFile {
    param(
        [Parameter(Mandatory)]
        [string]$SelectedStage,

        [Parameter(Mandatory)]
        [psobject]$Configuration
    )

    $values = if ($SelectedStage -eq 'bootstrap') {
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
        if (-not (Test-MissingValue -Value $budgets.startDate)) {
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
            $assignments['contributors'] = [ordered]@{
                principal_id = [string]$Configuration.workspaceGroups.contributor
                role         = 'Contributor'
            }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$Configuration.workspaceGroups.viewer)) {
            $assignments['viewers'] = [ordered]@{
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

    $variablesPath = Join-Path ([System.IO.Path]::GetTempPath()) "fabric-foundation-$SelectedStage-$([guid]::NewGuid().ToString('N')).tfvars.json"
    $values | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $variablesPath -Encoding utf8NoBOM
    return $variablesPath
}

function Get-TerraformRoot {
    param([string]$SelectedStage)

    if ($SelectedStage -eq 'bootstrap') {
        return (Join-Path $repoRoot 'infra')
    }
    return (Join-Path $repoRoot "infra/environments/$SelectedStage")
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

function Test-BackendIsPopulated {
    param([psobject]$StateBackend)

    if ($null -eq $StateBackend) {
        return $false
    }
    foreach ($propertyName in @('resourceGroupName', 'storageAccountName')) {
        if ($StateBackend.PSObject.Properties.Name -notcontains $propertyName -or (Test-MissingValue -Value $StateBackend.$propertyName)) {
            return $false
        }
    }
    return $true
}

function Move-BootstrapStateToRemoteBackend {
    param(
        [Parameter(Mandatory)]
        [psobject]$StateBackend,

        [Parameter(Mandatory)]
        [string]$TerraformRoot
    )

    $localStatePath = Join-Path $TerraformRoot 'terraform.tfstate'
    try {
        $localState = Get-Content -LiteralPath $localStatePath -Raw | ConvertFrom-Json -Depth 100
    }
    catch {
        throw 'Local bootstrap state is missing or invalid; refusing remote state migration.'
    }
    if (
        $localState.PSObject.Properties.Name -notcontains 'lineage' -or [string]::IsNullOrWhiteSpace([string]$localState.lineage) -or
        $localState.PSObject.Properties.Name -notcontains 'serial'
    ) {
        throw 'Local bootstrap state has no lineage or serial; refusing remote state migration.'
    }

    $uploadResult = Get-NativeCommandOutput -Executable $AzureCliExecutable -Arguments @(
        'storage', 'blob', 'upload', '--auth-mode', 'login',
        '--account-name', [string]$StateBackend.storageAccountName,
        '--container-name', [string]$StateBackend.containerName,
        '--name', [string]$StateBackend.key,
        '--file', $localStatePath, '--overwrite', 'false', '--if-none-match', '*',
        '--output', 'none', '--only-show-errors'
    ) -AllowFailure
    if ($uploadResult.ExitCode -ne 0) {
        throw "Atomic creation of remote Terraform state failed at key '$($StateBackend.key)'. No remote state was overwritten. Verify Blob access and use the documented recovery procedure if the key already exists."
    }

    $backendFile = Join-Path $TerraformRoot 'backend.tf'
    $backendFileCreated = $false
    try {
        if (-not (Test-Path -LiteralPath $backendFile)) {
            Copy-Item -LiteralPath (Join-Path $TerraformRoot 'backend.tf.example') -Destination $backendFile
            $backendFileCreated = $true
        }

        $initArguments = @("-chdir=$TerraformRoot", 'init', '-reconfigure', '-input=false')
        $initArguments += Get-BackendArguments -StateBackend $StateBackend
        Invoke-NativeCommand -Executable $TerraformExecutable -Arguments $initArguments

        $statePull = Get-NativeCommandOutput -Executable $TerraformExecutable -Arguments @("-chdir=$TerraformRoot", 'state', 'pull')
        $remoteState = $statePull.Output | ConvertFrom-Json -Depth 100
        if (
            [string]$remoteState.lineage -cne [string]$localState.lineage -or
            [long]$remoteState.serial -ne [long]$localState.serial
        ) {
            throw 'Remote state identity does not match the local bootstrap state.'
        }

        Get-ChildItem -Path $TerraformRoot -Filter 'terraform.tfstate*' -File -ErrorAction SilentlyContinue | Remove-Item -Force
        Write-Host 'Bootstrap state created atomically in Azure Blob, verified, and removed locally.'
    }
    catch {
        if ($backendFileCreated) {
            Remove-Item -LiteralPath $backendFile -Force -ErrorAction SilentlyContinue
        }
        throw 'Remote state was created atomically, but Terraform backend verification failed. Local state was retained; follow the documented state recovery procedure.'
    }
}

function Initialize-TerraformRoot {
    param(
        [string]$SelectedStage,
        [psobject]$Configuration,
        [string]$TerraformRoot
    )

    $arguments = @("-chdir=$TerraformRoot", 'init', '-reconfigure', '-input=false')
    $bootstrapBackendFile = Join-Path $repoRoot 'infra/backend.tf'
    if ($SelectedStage -eq 'bootstrap') {
        $backendConfigured = Test-BackendIsPopulated -StateBackend $Configuration.stateBackend
        if ($backendConfigured) {
            Assert-BackendConfiguration -StateBackend $Configuration.stateBackend -ExpectedKey 'bootstrap.tfstate'
            $localStateExists = Test-Path -LiteralPath (Join-Path $TerraformRoot 'terraform.tfstate')
            if ($localStateExists) {
                Move-BootstrapStateToRemoteBackend -StateBackend $Configuration.stateBackend -TerraformRoot $TerraformRoot
                return
            }
            if (-not (Test-Path -LiteralPath $bootstrapBackendFile)) {
                Copy-Item -LiteralPath (Join-Path $repoRoot 'infra/backend.tf.example') -Destination $bootstrapBackendFile
            }
            $arguments += Get-BackendArguments -StateBackend $Configuration.stateBackend
            Invoke-NativeCommand -Executable $TerraformExecutable -Arguments $arguments
            return
        }

        if (Test-Path -LiteralPath $bootstrapBackendFile) {
            throw 'infra/backend.tf exists but stateBackend is incomplete. Restore the ignored bootstrap variables file or remove backend.tf only when intentionally recovering local state.'
        }
        Invoke-NativeCommand -Executable $TerraformExecutable -Arguments $arguments
        return
    }

    Assert-BackendConfiguration -StateBackend $Configuration.stateBackend -ExpectedKey "$SelectedStage.tfstate"
    $arguments += Get-BackendArguments -StateBackend $Configuration.stateBackend
    Invoke-NativeCommand -Executable $TerraformExecutable -Arguments $arguments
}

function Update-EnvironmentVariablesFiles {
    param(
        [psobject]$BootstrapConfiguration,
        [psobject]$StateBackend
    )

    foreach ($environment in @('dev', 'prod')) {
        $environmentPath = Join-Path $deploymentDirectory "$environment.local.json"
        if (Test-Path -LiteralPath $environmentPath) {
            $environmentConfiguration = Get-Content -LiteralPath $environmentPath -Raw | ConvertFrom-Json -Depth 20
        }
        else {
            $templatePath = Join-Path $deploymentDirectory "$environment.example.json"
            Copy-Item -LiteralPath $templatePath -Destination $environmentPath
            $environmentConfiguration = Get-Content -LiteralPath $environmentPath -Raw | ConvertFrom-Json -Depth 20
        }

        Set-ObjectProperty -InputObject $environmentConfiguration -Name 'subscription' -Value ([string]$BootstrapConfiguration.subscription)
        Set-ObjectProperty -InputObject $environmentConfiguration -Name 'resourceSuffix' -Value ([string]$BootstrapConfiguration.resourceSuffix)
        Set-ObjectProperty -InputObject $environmentConfiguration -Name 'owner' -Value ([string]$BootstrapConfiguration.owner)
        Set-ObjectProperty -InputObject $environmentConfiguration -Name 'costCenter' -Value ([string]$BootstrapConfiguration.costCenter)
        $environmentBackend = Get-OrCreateObjectProperty -InputObject $environmentConfiguration -Name 'stateBackend'
        Set-ObjectProperty -InputObject $environmentBackend -Name 'resourceGroupName' -Value ([string]$StateBackend.resourceGroupName)
        Set-ObjectProperty -InputObject $environmentBackend -Name 'storageAccountName' -Value ([string]$StateBackend.storageAccountName)
        Set-ObjectProperty -InputObject $environmentBackend -Name 'containerName' -Value ([string]$StateBackend.containerName)
        Set-ObjectProperty -InputObject $environmentBackend -Name 'key' -Value "$environment.tfstate"
        Save-Configuration -Configuration $environmentConfiguration -Path $environmentPath
        Write-Host "Updated ignored $environment variables file: $environmentPath"
    }
}

function Complete-BootstrapStateMigration {
    param(
        [psobject]$Configuration,
        [string]$VariablesPath
    )

    $bootstrapRoot = Join-Path $repoRoot 'infra'
    $outputResult = Get-NativeCommandOutput -Executable $TerraformExecutable -Arguments @("-chdir=$bootstrapRoot", 'output', '-json')
    $outputs = $outputResult.Output | ConvertFrom-Json -Depth 20
    $stateBackend = $outputs.state_backend.value
    $configurationBackend = Get-OrCreateObjectProperty -InputObject $Configuration -Name 'stateBackend'
    Set-ObjectProperty -InputObject $configurationBackend -Name 'resourceGroupName' -Value ([string]$stateBackend.resource_group_name)
    Set-ObjectProperty -InputObject $configurationBackend -Name 'storageAccountName' -Value ([string]$stateBackend.storage_account_name)
    Set-ObjectProperty -InputObject $configurationBackend -Name 'containerName' -Value ([string]$stateBackend.container_name)
    Set-ObjectProperty -InputObject $configurationBackend -Name 'key' -Value 'bootstrap.tfstate'
    Save-Configuration -Configuration $Configuration -Path $VariablesPath

    $backendFile = Join-Path $repoRoot 'infra/backend.tf'
    $localStatePath = Join-Path $bootstrapRoot 'terraform.tfstate'
    if (Test-Path -LiteralPath $localStatePath) {
        Move-BootstrapStateToRemoteBackend -StateBackend $configurationBackend -TerraformRoot $bootstrapRoot
    }
    elseif (-not (Test-Path -LiteralPath $backendFile)) {
        throw 'Bootstrap apply completed without a local state file or configured remote backend. Stop and investigate before another apply.'
    }

    Update-EnvironmentVariablesFiles -BootstrapConfiguration $Configuration -StateBackend $configurationBackend
}

$selectedStage = Get-StageSelection
if ($NonInteractive -and -not $PlanOnly -and -not $ValidateVariablesOnly) {
    throw 'NonInteractive can be used only with PlanOnly or ValidateVariablesOnly. Apply always requires an explicit interactive confirmation.'
}

$configurationResult = Get-Configuration -SelectedStage $selectedStage
$configuration = $configurationResult.Configuration
if ($selectedStage -eq 'bootstrap') {
    Complete-BootstrapConfiguration -Configuration $configuration
}
else {
    Complete-EnvironmentConfiguration -Configuration $configuration -SelectedStage $selectedStage
}
Assert-NoCredentialFields -InputObject $configuration
Save-Configuration -Configuration $configuration -Path $configurationResult.Path
Write-Host "Deployment variables validated: $($configurationResult.Path)"

if ($ValidateVariablesOnly) {
    Write-Host 'Variable validation completed; Terraform was not invoked.'
    return
}

Ensure-CommandPrerequisites
Assert-AzureCliAuthenticationIsolation
$azureContextState = $null
$providerEnvironmentState = $null
$terraformVariablesPath = $null
$planPath = $null

try {
    $providerEnvironmentState = Set-AzureCliProviderEnvironment
    $azureContextState = Ensure-AzureContext -Configuration $configuration
    Ensure-FabricProviderRegistration -SelectedStage $selectedStage
    Ensure-FabricApiAccess -SelectedStage $selectedStage -Configuration $configuration -AzureContextState $azureContextState
    Save-Configuration -Configuration $configuration -Path $configurationResult.Path
    Confirm-FabricTenantPrerequisites -SelectedStage $selectedStage

    $terraformRoot = Get-TerraformRoot -SelectedStage $selectedStage
    $terraformVariablesPath = New-TerraformVariablesFile -SelectedStage $selectedStage -Configuration $configuration
    $planPath = Join-Path ([System.IO.Path]::GetTempPath()) "fabric-foundation-$selectedStage-$([guid]::NewGuid().ToString('N')).tfplan"
    Initialize-TerraformRoot -SelectedStage $selectedStage -Configuration $configuration -TerraformRoot $terraformRoot
    Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @(
        "-chdir=$terraformRoot", 'plan', '-input=false', '-lock-timeout=5m',
        "-var-file=$terraformVariablesPath", "-out=$planPath"
    )

    if ($PlanOnly) {
        Write-Host 'Plan completed. No resources were changed.'
        return
    }

    Write-Host "Review the Terraform plan above. This will deploy the $selectedStage stage."
    $applyConfirmation = Read-Host "Type APPLY $selectedStage to continue"
    if ($applyConfirmation -cne "APPLY $selectedStage") {
        Write-Host 'Apply cancelled. No resources were changed.'
        return
    }

    Invoke-NativeCommand -Executable $TerraformExecutable -Arguments @("-chdir=$terraformRoot", 'apply', '-input=false', '-auto-approve', $planPath)
    Write-Host "$selectedStage deployment completed."

    if ($selectedStage -eq 'bootstrap') {
        Complete-BootstrapStateMigration -Configuration $configuration -VariablesPath $configurationResult.Path
    }
}
finally {
    if ($planPath -and (Test-Path -LiteralPath $planPath)) {
        Remove-Item -LiteralPath $planPath -Force
    }
    if ($terraformVariablesPath -and (Test-Path -LiteralPath $terraformVariablesPath)) {
        Remove-Item -LiteralPath $terraformVariablesPath -Force
    }
    if ($azureContextState) {
        Restore-AzureContext -OriginalSubscriptionId $azureContextState.OriginalSubscriptionId
    }
    if ($providerEnvironmentState) {
        Restore-ProviderEnvironment -OriginalValues $providerEnvironmentState
    }
}
