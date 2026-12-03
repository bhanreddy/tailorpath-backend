# TailorPath Phase 01 — Independent Security Audit

> **Audit Standard:** Zero trust of client state; verify Supabase Data API boundaries, Express auth/authz middleware, cryptographic token verification, financial ledger immutability, secret handling, and privacy controls (DPDP Act 2023 alignment).

---

## 1. Confirmed Security Findings & Remediations

| ID | Severity | Vulnerability & Location | Status & Verification |
|---|---|---|---|
| `P0-SEC-01` | **P0 Critical** | **Cross-Organization Privilege Escalation** in `backend/src/middleware/authenticate.ts` & `0009` `app_has_role()` — `user_roles` query loaded all org-scoped roles regardless of `X-Organization-Id`. | **Fixed & Tested:** Express now loads only `organization_id IS NULL` + active verified `requestedOrgId` roles; PostgreSQL `app_has_role` filters `ur.organization_id IS NULL`. Tested in `tests/api/foundation.test.ts`. |
| `P0-SEC-02` | **P0 Critical** | **RPC Role/Membership Enumeration** in `0009_security_rls_functions.sql` — `app_has_role(p_user_id, ...)` and `app_is_org_member(p_user_id, ...)` (`SECURITY DEFINER`, `GRANT EXECUTE TO authenticated`) accepted arbitrary target UUIDs. | **Fixed & Tested:** Blocked `anon`/`authenticated` calls where `p_user_id IS DISTINCT FROM app_current_user_id()`; guarded `reserve_inventory_stock()` against direct client role invocation. Tested in `tests/database/schema.test.ts`. |
| `P0-DB-01` | **P0 Critical** | **Unmoderated Product/Vendor Read Bypass & Missing `storage.objects` Policies** in `0009_security_rls_functions.sql`. | **Fixed & Tested:** Tightened public `SELECT` policies on `product_variants`, `product_media`, `vendor_offers`, `price_tiers` to check parent `products.moderation_status = 'approved'` and approved active `vendors`; added guarded `storage.objects` policies. |
| `P0-SEC-03` | **P0 Critical** | **False Authenticated Partner Bypass & Exposed Admin/Dev Prototypes** in `welcome.tsx`, `workspaceStore.ts`, `account.tsx`, `admin/index.tsx`, `dev/gallery.tsx`. | **Fixed & Verified:** Replaced pretend Google/Apple `setTimeout` login with honest Supabase config notices; isolated prototype partner workspaces, admin preview, and dev gallery strictly behind `IS_DEV_FIXTURES_ACTIVE`. |
| `P1-BE-01/02` | **P1 High** | **Stack/Internal Error Leakage on Validation & CORS** (`errorHandler.ts`, `app.ts`, `env.ts`) — Invalid CAD bounds and blocked CORS origins returned HTTP 500; production env allowed `localhost` CORS. | **Fixed & Tested:** `ZodError -> 422 VALIDATION_ERROR`; CORS rejection -> `403 FORBIDDEN`; production `env.ts` blocks `*` and `localhost` CORS origins. |
| `P1-BE-04` | **P1 High** | **JWKS Verification Bypassed When Secret Configured** (`authenticate.ts`) — Presence of `SUPABASE_JWT_SECRET` bypassed `SUPABASE_JWKS_URL`. | **Fixed:** JWKS URL takes explicit precedence with algorithm pinning `['ES256', 'RS256']`. |
| `P1-FE-03` | **P1 High** | **Native `SecureStore` 2048-Byte Truncation Risk** (`frontend/src/services/supabase.ts`) — Large Supabase JWT sessions risk key corruption/logout loops on iOS Keychain & Android. | **Fixed & Tested:** Implemented deterministic 1800-byte chunking + stale tail cleanup (`createChunkedSecureStorage`) verified in `frontend/tests/core.test.ts`. |
| `P2-SEC-01` | **P2 Medium** | **Hardcoded Sandbox Webhook Secret Literal** (`backend/src/integrations/registry.ts`). | **Fixed:** Removed inline default secret string literal; sandbox verification fails closed unless `SANDBOX_WEBHOOK_SECRET` (or test constructor arg) is supplied in non-production. |

---

## 2. Database & Direct PostgREST Access Verification

Executed against PGlite WASM PostgreSQL running as `ROLE authenticated`:
- `SELECT` on `public.orders` returns only rows where `user_id = request.jwt.claim.sub`.
- `INSERT` into `public.orders` as `authenticated` fails with `permission denied for table orders`.
- `UPDATE` and `DELETE` on `public.financial_ledger_entries` (and `audit_logs`) fail with `table is append-only and immutable`.
- `SELECT` on unapproved `product_variants` returns `0` rows under `authenticated` role.
- Probing another user via `app_has_role(other_uid, ...)` or `app_is_org_member(other_uid, org)` as `authenticated` returns `false`.

---

## 3. Remaining Unverified Security Controls (Require Live Credentials / Slices)

1. **Web Admin Token Storage (`localStorage` XSS Exposure):** Expo Web `supabase.ts` falls back to browser `window.localStorage` until the dedicated HTTP-only cookie proxy or strict CSP Web Admin session pattern is implemented in **Slice 12**.
2. **Express Database Role Permission Separation:** Schema tests run with PGlite table owner + `SET LOCAL ROLE authenticated`. In managed Supabase/Postgres, verify the dedicated `tailorpath_api` role privilege configuration (`BYPASSRLS` vs comprehensive CRUD policies) when provisioning production DB roles.
3. **Live Supabase GoTrue JWKS Verification:** Tested with deterministic mock `JwtVerifier` in `foundation.test.ts`; live JWKS key rotation + Apple/Google ID token verification cannot run without live Supabase credentials.
4. **Raw-Body Razorpay Webhook Route & Media Magic-Byte Scanner:** HMAC-SHA256 adapter and `/api/v1/webhooks` `express.raw()` hook are verified in unit tests; live webhook endpoint replay and malware/magic-byte verification execute in Slices 3 & 8.
5. **Sensitive Rate Limiters:** `sensitiveActionRateLimiter` is exported and ready in `rateLimit.ts`, awaiting attachment to Slice 1 auth/OTP and Slice 3 checkout endpoints.

## Phase 13 security verification · 1 December 2026

The Phase 01 findings above describe the historical audit. Phase 13 added least-privilege protection for legacy Supabase object defaults, sanitized database readiness and request correlation, and rate limiting before body parsing. Local verification covers client role grants and an upgraded schema, separate workspace actors, fixture JWT verification, MFA assurance, masking, approval replay and revocation. [Defect register](DEFECT_REGISTER.md) · [Authorization matrix](AUTHORIZATION_TEST_MATRIX.md)

- Supabase Data API grants and RLS protect separate boundaries. Migration `0067` leaves application views, write privileges, sequences and private routines unavailable to the client roles while preserving narrow existing reads. It leaves extension objects and the managed `storage` schema outside the sweep. The default-privilege changes apply to the migration owner. Verify ownership, schemas, storage policies and publication settings in managed staging. [Supabase API hardening](https://supabase.com/docs/guides/api/securing-your-api)
- `TRUST_PROXY_HOPS` defaults to zero. Deployment must match the exact proxy chain and prevent direct ingress if enabling proxy trust. The in-process limiter is per replica. Rate-limit and webhook delivery behavior across multiple replicas are unverified.
- Both post-change lockfile audits reported zero known advisories. Overrides address the [cross-spawn advisory](https://github.com/advisories/GHSA-ghv9-86vm-4v8m), both [glob](https://github.com/advisories/GHSA-3g3m-2fjr-6pw4) [advisories](https://github.com/advisories/GHSA-qxr8-q827-836c), and [minimatch](https://github.com/advisories/GHSA-g3hv-75wg-m249). Expo, Jest and build checks were rerun after the changes.
- Gitleaks scanned the available Git history, tracked and unignored working files, and the local web export. It flagged the known synthetic webhook test string and the Firebase Android staging client key. The history fingerprints are narrow. Verify provider restrictions for the public Firebase key. Staging server credentials remain outside the workspace. No genuine privileged secret was identified in these scans.
- Semgrep ran 74 rules on 370 targets with zero findings. It reported two partially parsed TSX files. Scanner scope and exclusions limit this result. [Tool evidence](phase13-verification/security-tool-results.json)
- CycloneDX SBOMs and production license inventories were generated. The frontend inventory includes OFL, MPL and an either/or license containing GPL. Distribution obligations need owner review. Media provenance and asset licensing review remain open. [Backend SBOM](phase13-verification/sbom.cdx.json.gz) · [Frontend SBOM](../../frontend/docs/phase13-verification/sbom.cdx.json.gz)
- Current reference set checked for the security review. Comprehensive ASVS and MASVS acceptance remains open, including hosted role and file boundaries, native secure storage recovery, malicious file handling and distributed traffic controls. [OWASP ASVS](https://owasp.org/www-project-application-security-verification-standard/) · [OWASP API Security](https://owasp.org/API-Security/) · [OWASP MASVS](https://mas.owasp.org/MASVS/) · [Razorpay security guidance](https://razorpay.com/security/checklist/)
