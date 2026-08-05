[CmdletBinding()]
param(
    [switch]$TrackedOnly,
    [switch]$IncludeHistory
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

$forbiddenFilePattern = [regex]::new(
    '(?i)(^|/)(?:\.env(?:\..*)?|local\.settings\.json|\.dev\.vars|terraform\.rc|\.terraformrc|backend\.hcl|infra/backend\.tf(?:\.teardown-backup)?|(?:override|.*_override)\.tf|deployment/.*\.local\.json|.*\.tfbackend|.*\.tfstate(?:\..*)?|.*\.tfvars(?:\.json)?|.*\.auto\.tfvars(?:\.json)?|.*\.(?:tfplan|plan)|.*\.(?:pem|pfx|p12|key|publishsettings)|azureProfile\.json|msal_token_cache\..*|\.azure/insights\.json)$'
)

$secretPatterns = @(
    @{
        Name  = 'Private key'
        Regex = [regex]::new(('-----BEGIN ' + '[A-Z0-9 ]*PRIVATE KEY-----'))
    },
    @{
        Name  = 'GitHub token'
        Regex = [regex]::new(('gh' + '[pousr]_[A-Za-z0-9]{30,}'))
    },
    @{
        Name  = 'GitHub fine-grained token'
        Regex = [regex]::new(('github_' + 'pat_[A-Za-z0-9_]{40,}'))
    },
    @{
        Name  = 'Azure Storage account key'
        Regex = [regex]::new(('Account' + 'Key\s*=\s*[^;\s]{20,}'), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    },
    @{
        Name  = 'Signed access signature'
        Regex = [regex]::new(('(?:\?|&)' + 'sig=[A-Za-z0-9%+/=]{16,}'), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    },
    @{
        Name  = 'JSON web token'
        Regex = [regex]::new(('eyJ' + '[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'))
    },
    @{
        Name  = 'Email address or user principal name'
        Regex = [regex]::new(('[A-Za-z0-9._%+\-]+' + '@' + '[A-Za-z0-9.\-]+\.[A-Za-z]{2,}'))
    },
    @{
        Name  = 'GUID-shaped tenant or resource identifier'
        Regex = [regex]::new(('[0-9A-Fa-f]{8}' + '-[0-9A-Fa-f]{4}-[1-5][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}'))
    },
    @{
        Name  = 'Literal GitHub repository identity in OIDC subject'
        Regex = [regex]::new(('repo:' + '(?!\$\{|<|replace-)[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+:'))
    },
    @{
        Name  = 'Likely inline credential'
        Regex = [regex]::new(
            '(?im)^\s*(?:client[_-]?secret|password|access[_-]?token|refresh[_-]?token)\s*[:=]\s*["'']?(?!\$\{|var\.|local\.|env\.|os\.|null\b|<)[A-Za-z0-9_./+=-]{16,}'
        )
    }
)

$allowedCommitNames = @(
    'UK Health SE Team',
    'GitHub',
    'dependabot[bot]',
    'github-actions[bot]'
)
$allowedCommitEmails = @(
    ('noreply' + '@' + 'users.noreply.github.com'),
    ('noreply' + '@' + 'github.com')
)
$allowedBotEmailPattern = [regex]::new(
    ('^[0-9]+\+(?:dependabot|github-actions)\[bot\]' + '@' + 'users\.noreply\.github\.com$'),
    [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
)

Push-Location $repoRoot
try {
    $gitArguments = @('ls-files')
    if (-not $TrackedOnly) {
        $gitArguments += @('--cached', '--others', '--exclude-standard')
    }

    $files = & git @gitArguments
    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to enumerate repository files with git.'
    }

    $violations = [System.Collections.Generic.List[string]]::new()

    foreach ($file in $files) {
        $normalizedFile = $file.Replace('\', '/')
        $isTemplate = $normalizedFile -match '(?i)\.(?:example|sample|template)$'

        if (-not $isTemplate -and $forbiddenFilePattern.IsMatch($normalizedFile)) {
            $violations.Add("Forbidden file: $normalizedFile")
            continue
        }

        $path = Join-Path $repoRoot $file
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            continue
        }

        $content = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
        if ($null -eq $content -or $content.IndexOf([char]0) -ge 0) {
            continue
        }

        foreach ($pattern in $secretPatterns) {
            if ($pattern.Regex.IsMatch($content)) {
                $violations.Add("$($pattern.Name): $normalizedFile")
            }
        }
    }

    if ($IncludeHistory) {
        $historyPaths = & git log --all --name-only --format=
        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to enumerate historical repository paths.'
        }

        foreach ($historyPath in ($historyPaths | Where-Object { $_ } | Sort-Object -Unique)) {
            $normalizedPath = $historyPath.Replace('\', '/')
            $isTemplate = $normalizedPath -match '(?i)\.(?:example|sample|template)$'
            if (-not $isTemplate -and $forbiddenFilePattern.IsMatch($normalizedPath)) {
                $violations.Add("Forbidden historical file: $normalizedPath")
            }
        }

        $historyContent = & git log --all -p --no-ext-diff --format=
        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to inspect historical repository content.'
        }
        $historyText = $historyContent -join "`n"

        foreach ($pattern in $secretPatterns) {
            if ($pattern.Regex.IsMatch($historyText)) {
                $violations.Add("Historical $($pattern.Name)")
            }
        }

        $commitMetadata = & git log --all --format='%H%x09%an%x09%ae%x09%cn%x09%ce'
        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to inspect commit identities.'
        }

        foreach ($entry in $commitMetadata) {
            $fields = $entry -split "`t", 5
            if ($fields.Count -ne 5) {
                $violations.Add('Unparseable commit identity metadata')
                continue
            }

            $commit = $fields[0]
            foreach ($identity in @(
                    @{ Kind = 'author'; Name = $fields[1]; Email = $fields[2] },
                    @{ Kind = 'committer'; Name = $fields[3]; Email = $fields[4] }
                )) {
                if ($identity.Name -notin $allowedCommitNames) {
                    $violations.Add("Unapproved historical $($identity.Kind) name in commit $commit")
                }

                $emailAllowed = $identity.Email -in $allowedCommitEmails -or $allowedBotEmailPattern.IsMatch($identity.Email)
                if (-not $emailAllowed) {
                    $violations.Add("Personal historical $($identity.Kind) email in commit $commit")
                }
            }
        }
    }

    if ($violations.Count -gt 0) {
        $violations | Sort-Object -Unique | ForEach-Object { Write-Error $_ -ErrorAction Continue }
        throw 'Public repository safety check failed.'
    }

    $scope = if ($IncludeHistory) { 'files and Git history' } else { 'files' }
    Write-Output "Public repository safety check passed for $($files.Count) $scope."
}
finally {
    Pop-Location
}