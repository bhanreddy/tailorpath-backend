# TailorPath identity architecture

Supabase Auth owns sign-in, identity linking, provider verification and token refresh. Express verifies every protected request and checks the current database session and account status before loading permissions. PostgreSQL is authoritative for application roles, workspace eligibility and tenant membership.

```text
Expo / browser -> Supabase Auth -> Supabase access token
     |
     +-> Express /api/v1 -> JWT + current Auth session + current account
          |                   |
          |                   +-> profile, permissions and scoped membership
          +-> PostgreSQL transactional identity functions and audit history
          +-> Supabase Storage for mediated file writes and signed document links
```

## Data ownership

- `profiles` is keyed by `auth.users.id`. Initialization inserts the customer role and two preference records with conflict handling. Confirmed email and phone come from Auth's confirmed values. Provider profile metadata can suggest a name during setup.
- `user_roles` contains global and organization-linked grants. User-selected interests live in `user_preferences`.
- `verification_requests` is the application record. `partner_application_history` and `audit_logs` preserve decisions. `verification_documents` tracks each stored file and cleanup due dates.
- `addresses` retains the legacy delivery default and adds an independent service default. A per-profile row lock serializes default changes.
- `account_privacy_requests` records requests, processing decisions, and a temporary identity export. Existing orders and bookings retain separate JSON address snapshots protected against updates.

## Deployment and migration

Apply ordered SQL migrations through a database migration identity on disposable and staging Supabase projects first. Migration `0010_identity_lifecycle.sql` adds the Phase 02 tables, policies, routines, grants and a canonical role catalog. Run `pnpm db:build-schema` to regenerate the checked-in schema. Keep the business seed limited to test and staging unless each row is reviewed for production use.

Use a dedicated API login named `tailorpath_api` with `BYPASSRLS` and explicit object grants. Provision it before migration 0010 so its conditional grant block executes. With a pre-existing deployment, review the grants and apply the equivalent grants through the deployment identity. Provision a dedicated worker role. When it is named `tailorpath_worker`, migration 0010 adds the identity-maintenance grants. Pair them with the established queue and inventory grants. Run `pnpm worker:start` for retryable media cleanup and Auth erasure jobs. A missing membership or failed access check stops the business operation even though the server connection bypasses RLS.

PGlite validates ordered migrations and SQL policies with minimal Auth and Storage tables. Staging must validate roles, default privileges, Storage policies, GoTrue session columns and policy behavior against the actual Supabase release. Scope signed keys to the project, keep private responses uncached, and apply a shared gateway limit before running multiple API replicas.
