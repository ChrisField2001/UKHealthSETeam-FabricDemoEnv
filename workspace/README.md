# Fabric Item Definitions

This folder is reserved for source-controlled Microsoft Fabric item definitions. No items are included in the initial infrastructure foundation.

Before adding an item:

1. Confirm the item type supports Git or item-definition APIs, service-principal authentication, deployment, variables, and auto-binding as required.
2. Use synthetic data and environment-neutral definitions only.
3. Put environment-specific values in Fabric variable libraries or deployment parameterization, never in item source.
4. Do not modify Fabric-generated `logicalId` values.
5. Add post-deploy or post-sync automation for unsupported binding and initialization behavior.
6. Validate deployment to development before production approval.

Do not commit PBIX files with imported data, exported data, credentials, connection strings, notebook outputs containing records, or real tenant identifiers.