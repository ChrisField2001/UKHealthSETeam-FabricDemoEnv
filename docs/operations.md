# Operations and Recovery

## Capacity Operations

Install the Microsoft Fabric Capacity Metrics app as a capacity administrator after capacities exist. Refresh it after adding capacities, and review:

- CU utilization and sustained peak patterns.
- Interactive delay, rejection, and throttling events.
- Top workspaces, items, and operations.
- Storage growth and soft-deleted data.
- Paused-capacity carry-forward usage.

Metrics have processing latency and do not provide alert notifications. Resource-group budgets provide cost notifications, not capacity-health alerts.

Start at F2. Scale only after representative ingestion, transformation, refresh, and report concurrency tests demonstrate a sustained limit. Remember that background smoothing can hide overload in short tests.

Pause development capacity outside active demo periods only after confirming that no jobs or users need it. Pausing can settle smoothed overage charges and makes Fabric content unavailable.

## Monitoring Ownership

| Signal | Owner | Response |
| --- | --- | --- |
| Terraform state Blob access and failures | Platform operations | Investigate unexpected reads, writes, deletes, or authentication failures |
| Azure budget thresholds | Capacity owner | Validate expected use, optimize, pause, or resize |
| Capacity Metrics throttling or rejection | Fabric operations | Identify top consumer, optimize workload, then consider scaling |
| Fabric activity audit | Fabric administrator or security operations | Investigate unexpected administrative, sharing, export, or permission activity |
| Entra sign-in and role changes | Identity or security operations | Validate OIDC and privileged access activity |

Fabric activity export, Entra monitoring, and operational alert routing are tenant controls and are not provisioned by this initial Terraform foundation.

## Recovery Targets

These are demo objectives, not service-level agreements.

| Scope | RPO target | RTO target | Recovery source |
| --- | --- | --- | --- |
| Azure/Fabric infrastructure definitions | Last merged commit | Four business hours | Git plus versioned Terraform state |
| Terraform state | Last successful state write | Four business hours | GZRS Blob versions and soft delete while the state account exists; verified local state during teardown |
| Synthetic demo data | Regenerable | One business day | Approved generation or ingestion process |
| Fabric solution items | Not established yet | Not established yet | Must be defined when item definitions are added |

Do not claim Fabric item recovery from Terraform alone. Once solution items exist, version their definitions, define deployment sequencing and post-deploy actions, enable tenant Item Recovery, and test restoration.

Blob versioning and soft delete protect normal state operations only while the storage account remains available. Complete teardown intentionally destroys that account after moving and verifying bootstrap state locally. Do not assume Blob retention or storage-account recovery will remain available afterward; until bootstrap destruction succeeds, the retained local state file is the authoritative recovery source.

## Recovery Procedure

1. Stop automation and preserve diagnostic evidence.
2. Identify the last known-good Git commit and state Blob version.
3. Restore or copy the state Blob version without overwriting evidence.
4. Run `terraform plan` and review drift before any apply.
5. Recreate environment resources from the approved commit if necessary.
6. Regenerate synthetic data through the approved orchestration entry point.
7. Validate access, capacity health, lineage, and expected item relationships.
8. Record actual recovery time and update the runbook.

Exercise state recovery and environment recreation at least twice a year and after major provider or architecture changes.

## Accepted Shared-Identity Risk

Review the shared dev/prod identity decision quarterly. Move to separate identities and state containers before handling sensitive data, adding more teams, or assigning material business criticality.