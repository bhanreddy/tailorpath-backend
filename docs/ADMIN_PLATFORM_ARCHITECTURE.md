# Administrative platform architecture

Stage 12A extends the existing Expo and Express applications. The administration router is mounted inside the identity router. Existing commerce, service, marketplace, CAD, media, and identity routes still invoke their own domain commands. Their shared HTTP adapter enforces administrative assurance on `/admin/*`. The organization and role catalog, sessions, audit log, provider adapters, and financial ledger remain authoritative.

## Request boundary

1. Express verifies the Supabase access token against its expected issuer, audience, signing key, expiration, subject, and session identifier.
2. Identity checks that the Auth session belongs to the profile and still exists. Account status and role membership are loaded from PostgreSQL.
3. The administrative HTTP adapter rechecks active platform permissions. Privileged reads require AAL2 and a verified TOTP factor. Writes and restricted evidence reads require a TOTP verification within five minutes.
4. Existing domain commands enforce resource boundaries and business state. New governance commands independently recheck actor permissions in their transactions.
5. Sensitive commands record their outcome in the existing audit log. The refund worker and existing financial ledger retain responsibility for provider reconciliation and journal entries.

The organization header still selects an active membership for partner workflows. Administrative organization scope comes from an explicit grant and is applied to the requested resource. A permission-scoped summary excludes ERP records, payout data, legal identifiers, and private documents.

## Release boundary

The Stage 12A implementation has disposable PostgreSQL and browser fixture coverage. Managed Supabase migrations, live enrollment and recovery, shared rate limits for multiple replicas, and production grants still require staging acceptance. Department, region, case, and per-person financial limits remain open. Release status and all later stage dependencies are recorded in [the implementation report](PHASE_12_IMPLEMENTATION_REPORT.md).
