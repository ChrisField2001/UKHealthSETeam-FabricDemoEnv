# Deployment Guide

The repository is a validated scaffold. It has not deployed Azure or Fabric resources.

## Prerequisites

The bootstrap operator needs authority to create resource groups, role definitions, role assignments, budgets, locks, storage, monitoring, and managed identities in the target subscription. Terraform requires version 1.11 or later.

Before planning an environment:

1. Confirm UK South Fabric quota for two F2 capacities.
2. Confirm the `Microsoft.Fabric` resource provider is registered in the subscription.
3. Create a dedicated Entra security group for the deployment identity.
4. In the Fabric admin portal, enable these settings for that group:
   - **Service principals can call Fabric public APIs**.
   - **Service principals can create workspaces, connections, and deployment pipelines**.
5. For local interactive environment deployment, complete the Fabric provider's [user-context app registration guide](https://registry.terraform.io/providers/microsoft/fabric/1.12.0/docs/guides/auth_app_reg_user):
   - Grant and consent only the delegated Power BI Service and Microsoft Graph permissions required by the selected Fabric resources.
   - Expose the provider access scope and preauthorize Azure CLI.
   - Add the resulting `api://.../.default` value to `fabricLoginScope` in each ignored environment variable file, or enter it when prompted.
6. After bootstrap, add the managed identity service principal to the allowed group.
7. Create GitHub environments named `dev` and `prod`.
8. Restrict both environments to deployments from the default branch.
9. For `prod`, additionally require reviewers, prevent self-review, and disable administrator bypass.

## Interactive Deployment Wrapper

Use PowerShell 7 and authenticate with Azure CLI. The wrapper does not accept or store passwords, client secrets, tokens, certificates, or storage keys. It rejects environment variables that could make either Terraform provider use another identity.

A scoped login uses Azure CLI's normal user token cache. The wrapper refuses a tenant or user change and restores the previously selected subscription, but it does not clear valid cached sign-ins when the run ends.

```powershell
./scripts/Deploy-FabricFoundation.ps1
```

When `Stage` is omitted, select `bootstrap`, `dev`, or `prod` interactively. The wrapper:

1. Creates an ignored file under `deployment/<stage>.local.json` from its tracked template when needed.
2. Prompts only for missing required values and writes them back to that ignored file.
3. Rejects unknown fields, credential-shaped fields, invalid group IDs, invalid SKUs, and incorrect state keys.
4. Selects the requested Azure subscription through Azure CLI and restores the original CLI subscription afterward.
5. Verifies `Microsoft.Fabric` registration and requires both the configured provider-scope token and a Fabric API token for environment stages.
6. If either token is unavailable, performs the provider-documented scoped Azure CLI login using the required, ignored `fabricLoginScope` value.
7. Writes validated Terraform inputs to a transient `.tfvars.json` outside the repository.
8. Runs `terraform init` and `terraform plan`.
9. Requires typing `APPLY <stage>` before applying that exact transient plan.
10. Deletes transient plan and variable files in all completion paths and restores the original Azure CLI subscription.

Run the stages in this order:

```powershell
./scripts/Deploy-FabricFoundation.ps1 -Stage bootstrap
./scripts/Deploy-FabricFoundation.ps1 -Stage dev
./scripts/Deploy-FabricFoundation.ps1 -Stage prod
```

Bootstrap starts with local state only when no remote backend values exist. After the first successful apply, it atomically creates the destination Blob only if the state key is absent, reconnects Terraform to that backend, and verifies the remote lineage and serial before deleting local state. It then seeds the ignored development and production variable files with backend details. A concurrent or pre-existing Blob makes the create-only upload fail without overwriting it.

To review without applying:

```powershell
./scripts/Deploy-FabricFoundation.ps1 -Stage dev -PlanOnly
```

To validate a variable file without Azure or Terraform:

```powershell
./scripts/Deploy-FabricFoundation.ps1 -Stage dev -NonInteractive -ValidateVariablesOnly
```

Noninteractive plans require an explicit prerequisite attestation and can never apply:

```powershell
./scripts/Deploy-FabricFoundation.ps1 -Stage dev -PlanOnly -NonInteractive -FabricTenantPrerequisitesConfirmed
```

## Variable Files

Tracked templates are in `deployment/`. Real files use the `.local.json` suffix and are ignored by Git.

| File | Required environment-specific values |
| --- | --- |
| `bootstrap.local.json` | Subscription, resource suffix, accountable team/role, cost center, GitHub repository; optional budgets |
| `dev.local.json` | Subscription, shared suffix, owner, cost center, Admin group ID, and Fabric login scope; optional Contributor/Viewer groups and capacity admins |
| `prod.local.json` | Production equivalents with independent Entra groups and a required Fabric login scope |

Users can edit these JSON files directly before running the wrapper. Missing required values are prompted interactively. Never add authentication credentials to a variable file; the script rejects them.

## GitHub Environment Configuration

Store these values as environment **secrets**, even though most are identifiers, so public workflow logs mask them:

| Name | Source |
| --- | --- |
| `AZURE_CLIENT_ID` | `github_actions_identity.client_id` output |
| `AZURE_TENANT_ID` | `github_actions_identity.tenant_id` output |
| `AZURE_SUBSCRIPTION_ID` | `github_actions_identity.subscription_id` output |
| `RESOURCE_SUFFIX` | Same suffix used for bootstrap |
| `WORKSPACE_ADMIN_GROUP_ID` | Required environment-specific Workspace Admin group object ID |
| `WORKSPACE_CONTRIBUTOR_GROUP_ID` | Optional environment-specific Workspace Contributor group object ID |
| `WORKSPACE_VIEWER_GROUP_ID` | Optional environment-specific Workspace Viewer group object ID |
| `TFSTATE_RESOURCE_GROUP` | `state_backend.resource_group_name` output |
| `TFSTATE_STORAGE_ACCOUNT` | `state_backend.storage_account_name` output |
| `TFSTATE_CONTAINER` | `state_backend.container_name` output |

Store these non-sensitive values as GitHub environment variables:

- `OWNER`: accountable team or role, not a person's name.
- `COST_CENTER`: approved cost allocation label.
- `CAPACITY_SKU`: initially `F2`.

Store each group ID as a separate secret so GitHub masks every identifier that Terraform renders. Do not store the role map as one structured JSON secret because GitHub cannot reliably redact fields inside structured values.

Use different workspace groups for development and production. The production Contributor group must not reuse the development Contributor group.

## Plan Environments

Run **Terraform speculative plan** from GitHub Actions and select `dev` or `prod`. The workflow:

- Requests an OIDC token only after environment protection rules pass.
- Refuses to run from any branch other than the repository default branch.
- Uses a separate state key for each environment.
- Writes no plan file and uploads no plan artifact.
- Uses masked GitHub environment values for tenant metadata.

No automatic apply workflow is included. Apply only after reviewing the speculative plan and obtaining the required change approval.

## Advanced Direct Terraform Use

The wrapper is the supported path. Authorized operators can invoke Terraform directly only when troubleshooting or recovering state. Populate ignored `backend.hcl` and `terraform.tfvars` files under the selected environment root, then run:

```powershell
terraform -chdir=infra/environments/dev init -backend-config=backend.hcl
terraform -chdir=infra/environments/dev plan -var-file=terraform.tfvars
```

Use the equivalent production path only through the production approval process.

### Bootstrap State Recovery

If the wrapper reports that remote state was created but backend verification failed:

1. Stop all Terraform runs for the repository.
2. Preserve the local `infra/terraform.tfstate` and download `bootstrap.tfstate` from the configured state account to a secure temporary path using Azure CLI with `--auth-mode login`.
3. Compare the `lineage` and `serial` fields in both files.
4. If both fields match, create the ignored `infra/backend.tf` from its example, run `terraform init -reconfigure` with the four backend values from `bootstrap.local.json`, and confirm `terraform state pull` returns the same lineage and serial.
5. Remove local state files only after that verification succeeds.
6. If either field differs, preserve both copies and escalate for state reconciliation.

Never use `terraform init -force-copy`, `terraform state push -force`, or an overwrite-enabled Blob upload in this recovery path.

## Complete Teardown

The teardown wrapper removes the full Terraform-managed foundation and generated local configuration. It must run from an exclusive maintenance window with no concurrent local Terraform process or GitHub workflow using these state keys.

Keep all three ignored deployment files until teardown completes:

- `deployment/bootstrap.local.json`
- `deployment/dev.local.json`
- `deployment/prod.local.json`

The script validates that their subscription, suffix, deterministic platform resource group, suffix-derived state account, container, and stage-specific keys describe one foundation. Before every destroy plan it also inspects Terraform's JSON state, rejects unknown addresses, requires the platform resource-group anchor for non-empty bootstrap state and the capacity anchor for non-empty environment state, and verifies managed resource names against this repository's naming contract. An empty state can pass for an idempotent partial rerun; a non-empty state without its enduring anchor requires manual investigation. The wrapper refuses inherited Terraform provider credentials and uses the same Azure CLI and scoped Fabric user authentication as deployment.

Review every destroy plan without changing resources or local configuration:

```powershell
./scripts/Destroy-FabricFoundation.ps1 -PlanOnly
```

For unattended validation, attest the Fabric prerequisite explicitly. Noninteractive apply is prohibited:

```powershell
./scripts/Destroy-FabricFoundation.ps1 -PlanOnly -NonInteractive -FabricTenantPrerequisitesConfirmed
```

Run the guarded teardown interactively:

```powershell
./scripts/Destroy-FabricFoundation.ps1
```

The wrapper:

1. Validates the three deployment files and generates review destroy plans in `prod`, `dev`, `bootstrap` order.
2. Creates an ignored lifecycle override from `infra/teardown_override.tf.example`; the override is removed in `finally` and is never committed.
3. Requires `TEARDOWN <resourceSuffix>` before making any change.
4. Removes only the Terraform-managed production lock, refreshes a new destroy plan immediately before each apply, then destroys the production and development Fabric workspaces and capacities.
5. Requires `DESTROY BOOTSTRAP <resourceSuffix>` while the platform lock and remote bootstrap state are still intact.
6. Removes the Terraform-managed platform lock and pulls bootstrap state to a new local state file.
7. Verifies local lineage and serial, then deletes the remote state Blob only when its ETag still matches. A concurrent state change makes deletion fail and rolls Terraform back to the remote backend.
8. Replans bootstrap destruction from verified local state and removes the state account, identities, RBAC, monitoring, budgets, resource groups, and remaining bootstrap resources.
9. Confirms no managed bootstrap addresses remain before deleting generated local files.
10. Restores the original Azure CLI subscription and provider environment in all completion paths.

After successful teardown, the wrapper removes the standard `deployment/*.local.json` files, standard generated `infra/backend.tf`, local state files, Terraform working directories, transient plans/variables, and the lifecycle override it created. Explicit custom variable-file paths are retained because the wrapper does not delete arbitrary operator-selected files. A customized pre-existing backend file or pre-existing approved lifecycle override is preserved; during local-state recovery a customized backend can be held as ignored `infra/backend.tf.teardown-backup` until teardown completes.

### Teardown Boundary

The repository returns to its tracked, undeployed configuration. These externally managed settings remain unchanged because the foundation neither created them nor recorded their previous values:

- `Microsoft.Fabric` resource provider registration.
- Fabric tenant settings and their allowed security group.
- Entra security groups and the Fabric provider user-context app registration.
- GitHub environments, secrets, variables, and protection rules.
- Azure CLI cached user sign-ins.
- Any storage versions, delete markers, or account-recovery capability after the state account is removed. Azure retention features are not a teardown recovery guarantee.

Review and remove those items manually only when they are dedicated to this demo and no other workload depends on them. Automatically resetting shared tenant controls to platform defaults would be unsafe.

### Teardown Recovery

- If the first confirmation is declined, nothing changes.
- If the second confirmation is declined, both environments are gone, but the platform lock and remote bootstrap state remain intact. Keep all local deployment files and rerun the wrapper when ready.
- If conditional remote-state deletion fails, the wrapper removes the local duplicate and reconnects Terraform to the unchanged remote backend.
- If backend restoration itself is obstructed, remote state remains authoritative while the wrapper retains both `infra/terraform.tfstate` and `infra/backend.tf.teardown-backup`. Do not run Terraform until the backup is restored as `infra/backend.tf`, remote initialization succeeds, and the local duplicate is removed.
- If a failure occurs after state is localized, `infra/terraform.tfstate` is authoritative. Keep it, the deployment files, and any `infra/backend.tf.teardown-backup`; resolve the error and rerun the wrapper.
- If a non-empty partial state has lost its required platform or capacity anchor, stop automated teardown and reconcile the state/resources manually; do not bypass the identity check.
- If production teardown fails after its lock is removed, retain configuration and run the deployment wrapper for bootstrap to recreate managed locks before abandoning recovery.

Never manually delete the state account first, discard a retained local state file, use `terraform state push -force`, or commit generated teardown files.