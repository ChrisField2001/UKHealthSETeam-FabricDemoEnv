# Fabric Governance Baseline

## Mandatory Scope

Only synthetic data is permitted. The environment is not approved for patient-identifiable data, NHS operational records, production credentials, or regulated workloads. A move beyond synthetic data requires a new security, privacy, networking, resilience, and compliance assessment.

## Administrative Model

| Control | Baseline |
| --- | --- |
| Fabric administrators | Two to four named administrators, eligible through PIM where available |
| Capacity administration | Deployment identity plus approved operational administrators |
| Workspace administration | One environment-specific Entra Admin group |
| Content development | Separate Contributor groups for development and production |
| Consumption | Viewer groups; distribute reports through apps when appropriate |
| Direct user access | Prohibited except time-bound incident response |

Use Conditional Access and multifactor authentication for human administrators. Review privileged and workspace group membership at least quarterly.

## Required Tenant Settings

| Setting | Baseline |
| --- | --- |
| Service principals can call Fabric public APIs | Enabled only for the deployment identity security group |
| Service principals can create workspaces, connections, and deployment pipelines | Enabled only for the deployment identity security group |
| Workspace creation | Restricted to approved creator groups |
| Publish to web | Disabled |
| External guest access and sharing | Disabled unless a documented exception is approved |
| External data sharing | Disabled unless a documented exception is approved |
| Item Recovery | Enabled with an approved 7-90 day retention period |
| Fabric audit activities | Retained and reviewed through Purview Audit or an approved export process |

Take and retain a tenant-settings snapshot after configuration and at least twice a year.

## Information Protection

- Enable Microsoft Purview sensitivity labels before onboarding data.
- Apply a tenant default label and an environment-appropriate workspace default.
- Require justification for label downgrades.
- Start Fabric DLP in monitoring mode, review results, then enforce controls once false positives are understood.
- Use lineage for change impact, data quality investigations, and audit evidence.

Labels and DLP do not make real healthcare data acceptable in this demo.

## Network Baseline

Public Fabric and state endpoints are accepted only because the demo uses synthetic data. Authentication, authorization, and TLS remain mandatory. Before handling sensitive data, reassess tenant or workspace private links, outbound access protection, managed private endpoints, DNS, runner connectivity, and feature compatibility.

## Lifecycle Governance

- All infrastructure changes use reviewed Terraform.
- Future Fabric item definitions live under `workspace/` and deploy through a reviewed release process.
- Direct production changes are prohibited except documented emergency action followed by reconciliation into Git.
- Preview features require a named owner, risk assessment, isolation, exit plan, and explicit approval.
- Production group membership, tenant settings, capacity use, costs, and audit findings are reviewed quarterly.

## Compliance Position

Microsoft Fabric supports many healthcare and ISO compliance offerings, but compliance is a shared responsibility. This repository provides technical guardrails only; it is not evidence of UK GDPR, NHS DSPT, clinical safety, records-management, or organizational policy compliance.