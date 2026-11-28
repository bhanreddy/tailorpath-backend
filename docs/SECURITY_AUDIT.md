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
