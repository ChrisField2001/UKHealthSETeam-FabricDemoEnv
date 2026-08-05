# Security Policy

## Data Boundary

This public repository and its Fabric environments are restricted to generated or explicitly approved synthetic data. Never store or process:

- Patient, citizen, employee, customer, or other personally identifiable data.
- NHS operational data, credentials, access tokens, certificates, connection strings, or private endpoints.
- Real tenant, subscription, client, group, workspace, or capacity identifiers in committed configuration.
- Terraform state, plan files, backend configuration, local variable files, or exported audit data.

Example files must contain obvious nonfunctional placeholders only.

## Authentication

GitHub Actions uses OIDC workload identity federation. No client secret is required or permitted. Tenant-specific identifiers are held as individual protected GitHub environment secrets so public workflow logs mask each value. Structured secrets containing multiple identifiers are prohibited because field values might not be redacted reliably.

## Required Checks

Run before every commit:

```powershell
./scripts/Test-Foundation.ps1
```

GitHub Actions also runs the repository safety scanner and Gitleaks against Git history. Do not bypass either check.

Manual commits must use the repository's generic team identity and no-reply address. Personal names, usernames, and email addresses in commit metadata are prohibited.

## Reporting Exposure

Do not open a public issue containing a suspected secret or sensitive record. If a credential is exposed:

1. Revoke or rotate it immediately.
2. Review audit and sign-in logs for misuse.
3. Remove it from the current tree and Git history.
4. Re-run the complete repository and history scans.

Deleting a secret from the latest commit does not make the credential safe; rotation is mandatory.