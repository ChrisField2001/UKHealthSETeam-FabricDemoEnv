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
5. After bootstrap, add the managed identity service principal to the allowed group.
6. Create GitHub environments named `dev` and `prod`.
7. Restrict both environments to deployments from the default branch.
8. For `prod`, additionally require reviewers, prevent self-review, and disable administrator bypass.

## Bootstrap

Create ignored local files from the examples in `infra/` and authenticate with a supported AzureRM method. Do not put credentials or real identifiers in a tracked file.

```powershell
terraform -chdir=infra init
terraform -chdir=infra plan -var-file=terraform.tfvars
terraform -chdir=infra apply -var-file=terraform.tfvars
```

The first apply uses local state because the tracked configuration contains only `backend.tf.example`, which Terraform doesn't load. After apply:

1. Copy `infra/backend.tf.example` to ignored `infra/backend.tf`.
2. Populate ignored `infra/backend.hcl` from the `state_backend` output.
3. Migrate bootstrap state into Azure Blob.

```powershell
Copy-Item infra/backend.tf.example infra/backend.tf
terraform -chdir=infra init -migrate-state -backend-config=backend.hcl
```

Verify the local state file no longer exists before continuing. The live bootstrap backend block, Terraform state, and backend configuration are blocked by `.gitignore` and repository safety checks.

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

## Local Environment Plan

Authorized operators can instead populate ignored `backend.hcl` and `terraform.tfvars` files under the selected environment root, then run:

```powershell
terraform -chdir=infra/environments/dev init -backend-config=backend.hcl
terraform -chdir=infra/environments/dev plan -var-file=terraform.tfvars
```

Use the equivalent production path only through the production approval process.

## Locks and Teardown

The platform and production resource groups have delete locks and Terraform `prevent_destroy` protections. A privileged operator must deliberately change both controls before teardown. Never disable them merely to make a failed pipeline pass.