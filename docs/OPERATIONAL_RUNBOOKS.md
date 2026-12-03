# Operational runbooks

## Provision initial administrative access

1. In the intended managed environment, provision separate named accounts for the governance requester, reviewer, and executor. Verify identity and organizational authorization. Use the Supabase Auth identity provider to create the account and have it complete ordinary onboarding. Have each operator enroll and verify their authenticator in **Edit profile** before any role grant.
2. Deploy the ordered migrations as the authorized database custodian. Run the API and workers using the existing dedicated roles and explicit object grants. Confirm that the API role cannot write role grants or change audit history.
3. Have the custodian use a reviewed transaction to grant the intended platform role to the known account UUID in `public.user_roles` with `organization_id IS NULL`. Record the provisioning decision and request identifier in the existing audit log. The suggested initial roles are `super_admin`, `admin_access_reviewer`, and `admin_access_executor`, each assigned to a different authorized identity.
4. Sign in as each operator, select the Administration workspace, and confirm administrative access through the enrolled factor. Verify that an AAL1 session receives a controlled rejection and a fresh TOTP challenge unlocks a protected write.
5. Make a test grant and revoke it through the approval workflow. Acceptance requires denial on the next protected request using the original session, the expected audit trail, and confirmation of ordinary customer access boundaries.

Document operator identifiers and request IDs in the access register. Supabase credentials, TOTP setup keys, and account recovery information belong in approved secret storage.

## End or suspend administrative access

An operator can end administrative access for the current session in **Access and verification**. For account-wide control the database custodian calls `public.admin_set_access_suspension(actor_uuid, target_uuid, true, reason, incident_reference)` in the affected environment. The attributed actor must have platform governance permission and be a different user from the target. The command audits the change. Revoke active Auth sessions through the approved Supabase procedure when the entire account or associated authenticator is compromised.

For recovery, verify the account and authenticator first. Use the same custodian procedure with `false` and a new traceable decision. The administrative gate rejects sessions created before restoration. Have the operator sign in again and reverify the authenticator. Stage 12A provides no temporary grants or user impersonation. The operational owner must agree an incident notification and recovery roster before production operation.

## Hold the release

Keep the Phase 12 routes in staging until the approved staging environment passes the Auth factor lifecycle, grant review, permission revocation, role provisioning, and database privilege checks. Migrations 0063–0066 change the admin access contract. Deploy the matching API and Expo client alongside the migration rollout. The new refund approval body requires its review version. Coordinate rollback as a forward repair so pending provider jobs retain their recorded refund reference.

## Phase 13 operations and alert ownership

Alert definitions below require hosted configuration and delivered test incidents. Use the application timestamps and provider dashboard as separate evidence.

| Signal | Proposed severity and owner | First checks and response |
| --- | --- | --- |
| Readiness 503 or sustained 5xx above 0.5% | P1 · platform | Check the server release, database connectivity, pool waits, ingress behavior and recent deploys. Hold new traffic until readiness and controlled probes recover. |
| Mixed read p95 above 400 ms or transactional write p95 above 700 ms | P2 · platform and database | Confirm scope and time window, inspect query plans, lock waits, pool and dependency timing. External provider latency needs its own series. |
| Repeated death, expired leases or rising oldest-job age | P1 · worker owner | Check worker version, role, backlogs and known command IDs. A final lost lease enters dead letter. Determine whether the side effect happened before replaying. |
| Provider event backlog or unmatched capture/refund | P1 · payments and finance | Match provider event, order and ledger group. Keep provider settlement, refunds and support available when safe. Escalate amount and currency discrepancies. |
| Private data exposure or role change irregularity | P0 · security | Freeze the affected authorization route, preserve protected evidence, revoke affected access and engage incident owners. |
| Video provider delay or notification send failure | P2 · media or messaging | Check provider status, worker retry state, signatures and message ownership. Verify the terminal state before manual intervention. |
| CAD export validation failure spike or inaccurate size report | P1 · CAD and domain owner | Retain engine version and inputs under private access. Disable the affected output after scope is established and schedule independent re-verification. |
| Mobile crash spike | P1 · mobile | Compare by signed artifact, OS and device class. Verify crash ingestion and redact personal data before support escalation. |

The queue matches completion and failure by lease owner and attempt. Do not manually set balances, clear a queue wholesale or retry a payment with a fresh provider key. The general outbox has durable storage. Independent outbox dispatch monitoring and replay procedures require a deployed publisher or explicit domain ownership. [Queue](../src/jobs/queue.ts) · [Disaster recovery](DISASTER_RECOVERY.md)
