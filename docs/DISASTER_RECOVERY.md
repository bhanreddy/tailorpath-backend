# Disaster recovery

## Isolated restoration drill

A custom-format archive of the disposable PostgreSQL 18.3 marketplace fixture was imported into a fresh database. `pg_restore --exit-on-error` completed in 1.110 seconds for this small dataset. Comparisons returned five catalog products, four published products, four fixture users, six inventory rows, 13 storage bucket metadata rows and 521 public foreign keys. The sensitive view remained unavailable to the anonymous role after the import. The compiled API returned 200 for readiness and product browse against the restored database. This drill includes database metadata for Storage. File bodies, managed roles, regional failure and standard provider credentials were outside its scope. [Restore evidence](phase13-verification/restore.json)

## Proposed recovery targets

| Asset and owner | Proposed RPO | Proposed RTO | Exercise required before release |
| --- | --- | --- | --- |
| PostgreSQL and ledger · database and finance | 15 minutes | 4 hours | Managed point-in-time restore, reconcile ledger totals and external events before reopening writes |
| Storage objects, CAD templates and learning assets · database and media | 24 hours | 8 hours | Recover object bytes, ACLs, checksums, reference integrity and signed URL controls in isolation |
| Configuration, releases and audit evidence · platform and security | Last approved revision | 2 hours | Recreate the deployed revision, scoped identities and alert integration without copying production secrets |

Targets are proposals and require named approvals. Proposed retention is 35 daily database copies, 90 days of encrypted Storage snapshots and immutable release manifests for the supported releases. Extend or shorten retention only after legal and operational review. Use separate scoped backup and restore identities and log each access.

## Recovery sequence

1. Classify the incident, preserve provider webhook evidence and bound new operations with the existing approved controls.
2. Restore into a new isolated database and Storage namespace. Inventory object identifiers, check rows and hashes, test permissions and confirm schema and version.
3. Reconcile pending orders, inventory holds, refunds, disbursements and digital access using authoritative records. Resolve ambiguity before reissuing any external action.
4. Verify roles, queue behavior and synthetic customer operations. Obtain platform, finance and security acceptance before replacing a live service.
5. Track the measured RTO and actual point in time. Record any lost writes and retain the original database for forensic review under policy.

Worker restart, stale attempts and provider response loss have local fixture coverage. Staging still needs API and worker process termination, connectivity loss, deliberately failed deployment and migration, queue backlogs, rollback and media/notification outages. [Operations](OPERATIONAL_RUNBOOKS.md)
