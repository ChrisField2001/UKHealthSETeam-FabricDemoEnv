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

Interactive deployments use ignored `deployment/*.local.json` files and Azure CLI authentication. The wrapper rejects credential fields, inherited provider authentication overrides (including access keys and SAS tokens), and repository-local variable files unless Git ignores them. Bootstrap state uses an atomic create-only Blob upload and is never force-migrated over an existing remote state object.

Interactive teardown uses the same identity isolation and requires two exact confirmations. It removes Terraform-managed locks individually, copies bootstrap state local, verifies lineage and serial, and conditionally deletes the remote Blob by ETag before destroying the state account. Generated lifecycle overrides, plans, variables, backend files, state, and local deployment files must remain ignored and are removed after successful teardown.

## Required Checks

Run before every commit:

```powershell
./scripts/Test-Foundation.ps1
```

GitHub Actions also runs the repository safety scanner and Gitleaks against files and commits reachable from Git refs. Dangling objects retrievable only by an exact object ID are outside automated history scans and require hosting-provider support to purge. Do not bypass either check.

Manual commits must use the repository's generic team identity and no-reply address. Personal names, usernames, and email addresses in commit metadata are prohibited.

## Reporting Exposure

Do not open a public issue containing a suspected secret or sensitive record. If a credential is exposed:

1. Revoke or rotate it immediately.
2. Review audit and sign-in logs for misuse.
3. Remove it from the current tree and Git history.
4. Re-run the complete repository and history scans.

Deleting a secret from the latest commit does not make the credential safe; rotation is mandatory.