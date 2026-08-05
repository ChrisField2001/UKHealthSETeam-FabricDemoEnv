# UK Health SE Team Fabric Demo Environment

A reusable Microsoft Fabric foundation aligned to current Microsoft guidance. It provisions isolated UK South development and production release environments while keeping every tenant-specific value outside this public repository.

## What It Creates

- GZRS Azure Blob remote state with versioning, soft delete, Entra-only authorization, diagnostics, and deletion protection.
- Secretless GitHub Actions authentication through workload identity federation.
- Separate F2 Fabric capacities and identity-enabled Fabric workspaces for development and production.
- Group-based Fabric workspace access and a least-privilege custom Azure role for capacity lifecycle management.
- Optional resource-group budgets and pinned Terraform providers.

The foundation is for **synthetic data only**. It is not approved for patient-identifiable, operational healthcare, or other sensitive data.

## Architecture

```mermaid
flowchart TB
	GH[GitHub Actions] -->|OIDC, no stored password| ID[Shared deployment identity]

	subgraph Platform[Platform resource group]
		ID
		State[GZRS Terraform state storage]
		Logs[Log Analytics]
		State -->|Audit logs and metrics| Logs
	end

	ID -->|State access| State
	ID -->|Capacity operator| DevRG
	ID -->|Capacity operator| ProdRG

	subgraph DevRG[Development resource group]
		DevCapacity[F2 Fabric capacity]
	end

	subgraph ProdRG[Production resource group]
		ProdCapacity[F2 Fabric capacity]
	end

	DevCapacity --> DevWorkspace[UK Health Fabric Demo - Dev]
	ProdCapacity --> ProdWorkspace[UK Health Fabric Demo - Prod]

	DevGroups[Development Entra groups] -->|Admin / Contributor / Viewer| DevWorkspace
	ProdGroups[Production Entra groups] -->|Admin / Contributor / Viewer| ProdWorkspace
```

Deployment happens in three independent Terraform runs:

1. **Bootstrap** creates remote state, diagnostics, OIDC identity, resource groups, scoped RBAC, optional budgets, and deletion locks.
2. **Development** creates the development capacity, workspace identity, and group permissions using `dev.tfstate`.
3. **Production** creates the equivalent isolated release environment using `prod.tfstate` after production approval.

## Current Boundary

This repository currently creates the governed platform foundation only. It does **not** yet create lakehouses, warehouses, medallion layers, pipelines, notebooks, semantic models, reports, or data. Future source-controlled Fabric item definitions belong under `workspace/`.

The shared GitHub identity and state container are an accepted demo tradeoff: development automation can reach production Azure RBAC and production state. Use separate identities and state containers before increasing data sensitivity, team access, or business criticality.

## Repository Layout

| Path | Purpose |
| --- | --- |
| `.azure/` | Approved architecture plan; local tenant insights are ignored. |
| `infra/` | Privileged bootstrap Terraform root. |
| `infra/modules/fabric_environment/` | Reusable capacity and workspace module. |
| `infra/environments/dev/` | Independent development root and state. |
| `infra/environments/prod/` | Independent production root and state. |
| `docs/` | Architecture, deployment, governance, and operations guidance. |
| `scripts/` | Public-repository and foundation validation. |
| `workspace/` | Future source-controlled Fabric item definitions. |

## Validate

Prerequisites: PowerShell 7+ and Terraform 1.11 or later.

```powershell
./scripts/Test-Foundation.ps1
```

## Deploy

The interactive wrapper creates ignored local JSON variable files, prompts for missing values, validates Azure and Fabric prerequisites, runs Terraform plan, and requires an exact confirmation before applying:

```powershell
./scripts/Deploy-FabricFoundation.ps1
```

Run the stages in order: `bootstrap`, `dev`, then `prod`. To generate a plan without applying:

```powershell
./scripts/Deploy-FabricFoundation.ps1 -Stage dev -PlanOnly
```

No deployment has been performed. Read [docs/deployment.md](docs/deployment.md) before deploying, and review the [approved plan](.azure/infrastructure-plan.json) and [governance baseline](docs/governance-baseline.md).

## Teardown

Review the complete reverse-order teardown without changing resources:

```powershell
./scripts/Destroy-FabricFoundation.ps1 -PlanOnly
```

Run the guarded interactive teardown only after reviewing those plans:

```powershell
./scripts/Destroy-FabricFoundation.ps1
```

The script destroys production, development, then bootstrap resources; safely moves bootstrap state local before removing its storage account; and removes generated local deployment files only after Terraform reports no managed resources. It does not change manually configured Fabric tenant settings, Entra objects, GitHub settings, or Azure provider registration. See [docs/deployment.md](docs/deployment.md#complete-teardown) for the confirmations, recovery behavior, and cleanup boundary.

## Primary Guidance

- [Microsoft Fabric Well-Architected workload](https://learn.microsoft.com/azure/well-architected/microsoft-fabric/overview)
- [Fabric architecture in the Cloud Adoption Framework](https://learn.microsoft.com/azure/cloud-adoption-framework/data/architecture-fabric-data-lake-unify-data-platform)
- [Fabric governance and security baselines](https://learn.microsoft.com/azure/cloud-adoption-framework/data/governance-security-baselines-fabric-data-lake-unify-data-platform)
- [Fabric CI/CD best practices](https://learn.microsoft.com/fabric/fundamentals/understand-best-practices-fabric-cicd)
