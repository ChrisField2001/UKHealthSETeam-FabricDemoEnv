# Foundation Architecture

## Scope

This foundation creates a UK South Microsoft Fabric demo platform for synthetic data. Development and production release stages use separate capacities, workspaces, Terraform roots, and state keys.

```mermaid
flowchart LR
    Operator[Privileged bootstrap operator] --> Bootstrap[Bootstrap Terraform root]
    Bootstrap --> State[Entra-only GZRS state]
    Bootstrap --> Identity[GitHub OIDC identity]
    Bootstrap --> DevRG[Development resource group]
    Bootstrap --> ProdRG[Production resource group]
    State --> Logs[Blob diagnostics]
    Identity -->|Custom capacity role| DevRG
    Identity -->|Custom capacity role| ProdRG
    GitHub[GitHub environments] -->|OIDC| Identity
    DevRG --> DevCap[F2 development capacity]
    ProdRG --> ProdCap[F2 production capacity]
    DevCap --> DevWS[Identity-enabled development workspace]
    ProdCap --> ProdWS[Identity-enabled production workspace]
    Entra[Entra security groups] --> DevWS
    Entra --> ProdWS
```

## Terraform Boundaries

| Root | Authentication | Owns |
| --- | --- | --- |
| `infra/` | Privileged interactive operator | State, logs, OIDC identity, resource groups, custom role, RBAC, budgets, locks |
| `infra/environments/dev/` | GitHub `dev` environment or authorized operator | Development capacity, workspace identity, workspace group roles |
| `infra/environments/prod/` | GitHub `prod` environment or authorized operator | Production capacity, workspace identity, workspace group roles |

Terraform never changes identity during a run. Bootstrap must complete before either environment root runs.

## Provider Boundaries

- AzureRM 5.0.1 manages Azure resources and `Microsoft.Fabric/capacities`.
- Microsoft Fabric 1.12.0 resolves the Fabric capacity ID and manages workspaces and workspace role assignments.
- Fabric provider preview mode is disabled.
- Dependency lock files are committed for every root.

## Security Decisions

- GitHub obtains short-lived tokens through OIDC. No client secrets exist.
- State uses Microsoft Entra authorization; Shared Key and anonymous Blob access are disabled.
- Workspace identities are system assigned for future access to supported resources.
- Workspace access accepts Entra groups only and requires exactly one Admin group.
- Public endpoints support GitHub-hosted runners. A private endpoint requires a VNet-connected runner and a future approved design change.

## Accepted Risk

The user selected one shared GitHub identity and one state container. A token issued through the development GitHub environment can therefore exercise the identity's production Azure role and read production state. GitHub production reviewers are a procedural release control, not an Azure identity boundary. Use separate identities and containers before increasing sensitivity or criticality.

## Deliberate Omissions

- No Fabric solution items or real data.
- No test environment.
- No Key Vault because there are no application secrets.
- No private endpoints, customer-managed keys, Multi-Geo, or OneLake disaster recovery.
- No preview Fabric capabilities.
- No automatic apply workflow.

These choices are appropriate only for the approved synthetic demo scope.