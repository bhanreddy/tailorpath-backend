# Tailor Studio architecture

Phase 06 extends the existing TailorPath API, Expo app and Supabase schema. The API verifies the session and the selected `X-Organization-Id`. Studio commands independently resolve an active member in an approved tailoring business or boutique. A `tailor_businesses` row relates the organization to its operational records.

Existing identity roles supply granular Studio permissions. The owner receives all Studio permissions. Managers operate CRM, orders, production, staffing, calendars, materials and designs. Accountants access receipts, documents, expenses and reports. Production workers receive scoped garment projections through active assignments. Inventory and financial records have separate permissions. Direct PostgREST access to the private Studio tables and callable functions is revoked from `anon` and `authenticated`.

PostgreSQL owns mutations and their audit events. Sensitive rows and business locks protect transitions, appointments, payments, inventory and document sequences. The API uses bounded cursor pages and private response caching directives. Outbox records and worker jobs carry internal resource identifiers. The worker publishes PDF artifacts and accumulates deduplicated internal alerts.

The public profile exposes name, city and an optional public description only when the owner enables publication. Managed branch permissions, business policy extensions, partner messaging and production deployment remain open. See [Phase 06 implementation report](PHASE_06_IMPLEMENTATION_REPORT.md).
