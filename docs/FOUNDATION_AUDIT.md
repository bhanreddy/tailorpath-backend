# TailorPath Phase 01 — Foundation Audit & Hardening Report

> **Audit Role:** Independent Principal Software Architect & Systems Auditor  
> **Scope:** Full repository (`backend/` & `frontend/`), dependencies, configurations, Express 5 API foundation, PostgreSQL migrations & `schema.sql`, CAD engine, and prototype UI.  
> **Non-Goal Verification:** No additional business feature slices (Slices 1–13) were implemented during Phase 01.

---

## 1. Repository & Dependency Audit

| Check Area | Finding | Resolution / Status |
|---|---|---|
| Top-level directory compliance | Strictly `backend/` and `frontend/` only (`total` 2 dirs). Zero rogue root directories. | **Verified** |
| Git ignore hygiene (`P2-ARCH-01`) | Neither `backend/` nor `frontend/` had a `.gitignore` file (`node_modules`, `.env`, `dist`, `.expo` exposed). | **Fixed:** Added `backend/.gitignore` and `frontend/.gitignore`. |
| Circular dependencies | Static AST import graph scan across `backend/src`, `frontend/src`, and `frontend/app` found `0` cycles. | **Verified** |
| Dependency lock & compatibility | Backend (`express ^5.3.0`, `zod ^4.6.7`, `@asteasolutions/zod-to-openapi ^9.1.0`, `pg ^8.23.1`, `@electric-sql/pglite ^0.6.1`); Frontend (`expo ~58.1.0`, `react-native 0.88.1`, `react 19.3.0`, `reanimated 4.7.1`, `gesture-handler ~3.3.0`, `@gorhom/bottom-sheet ^5.2.14`, `@shopify/flash-list ~2.3.2`, `@shopify/react-native-skia 2.14.0`, `@hookform/resolvers ^7.0.9`). | **Verified (`expo-doctor` 20/20)** |
| `Dockerfile` & `app.config.ts` | `backend/Dockerfile` fell back to `npm ci`/`npm run build` and omitted `openapi.json`; `frontend/app.config.ts` hardcoded `iosUrlScheme`. | **Fixed:** Updated `Dockerfile` to `pnpm install`/`pnpm build` copying `openapi.json`; parameterized `EXPO_PUBLIC_GOOGLE_IOS_URL_SCHEME`. |
| Documentation drift | `ARCHITECTURE.md` cited `@hookform/resolvers ^5.x` (`^7.0.9` actual); `DATABASE_DESIGN.md` misnamed `0001`/`0009` migrations and claimed storage policies existed; `DEPLOYMENT.md` misnamed `RAZORPAY_WEBHOOK_SECRET`; `NAVIGATION.md` listed non-existent layouts and `/` URL collisions. | **Fixed:** Realigned docs with verified codebase & route paths. |

---

## 2. Backend, Database & CAD Architecture Audit

### 2.1 Findings & Severity Catalogue (`P0` / `P1` / `P2` / `P3`)

#### `[P0-SEC-01]` Cross-Organization & Global RBAC Privilege Leakage (`RESOLVED`)
- **Description:** `loadUserAuthContext()` queried `public.user_roles WHERE ur.user_id = $1 AND ur.is_active = true` without scoping `ur.organization_id`, merging roles granted for Organization A into global requests and Organization B sessions. Same omission existed in PostgreSQL helper `public.app_has_role()`.
- **Evidence:** `backend/src/middleware/authenticate.ts:77-85`; `backend/supabase/migrations/0009_security_rls_functions.sql:30-45`.
- **Root Cause:** Missing filter separating `ur.organization_id IS NULL` (global roles) from `ur.organization_id = requestedOrgId`.
- **Impact:** Any user assigned an org-scoped role in Org A gained those role permissions when operating globally or switched to Org B.
- **Resolution:** Scoped Express auth loader to `ur.organization_id IS NULL OR ($2::uuid IS NOT NULL AND ur.organization_id = $2::uuid)` after `organization_members` membership verification; constrained `app_has_role()` to `ur.organization_id IS NULL`.
- **Acceptance Criteria:** Verified in `backend/tests/api/foundation.test.ts` (`vendor_owner` scoped to `orgA` is excluded without `X-Organization-Id` and denied on `orgB`).

#### `[P0-SEC-02]` Arbitrary User Role & Org Membership Enumeration via `SECURITY DEFINER` RPCs (`RESOLVED`)
- **Description & Evidence:** `0009_security_rls_functions.sql:30-61, 236-238` granted `EXECUTE` on `app_has_role(p_user_id, p_role_code)` and `app_is_org_member(p_user_id, p_org_id)` to `authenticated`. Both `SECURITY DEFINER` functions accepted any `p_user_id` UUID without checking caller identity.
- **Impact:** Any authenticated PostgREST Data API client could enumerate admin accounts and organization members across tenants.
- **Resolution:** Guarded both functions when `current_user IN ('anon', 'authenticated')` to return `false` if `p_user_id IS DISTINCT FROM public.app_current_user_id()`, plus blocked direct `authenticated`/`anon` calls to `reserve_inventory_stock()`.
- **Acceptance Criteria:** Verified in `backend/tests/database/schema.test.ts`.

#### `[P0-DB-01]` Public Catalog Variant/Offer Exposure & Missing `storage.objects` Policies (`RESOLVED`)
- **Description & Evidence:** `0009_security_rls_functions.sql` allowed public `SELECT` on `product_variants`, `product_media`, `vendor_offers`, and `price_tiers` without checking parent `products.moderation_status = 'approved'` / `deleted_at IS NULL` or approved active `vendors`. Additionally, 12 `storage.buckets` were created with zero `storage.objects` RLS policies.
- **Impact:** Draft/unmoderated products and unverified vendors were queryable via Supabase Data API; private storage bucket policy intent was unenforced in migrations.
- **Resolution:** Added parent moderation/vendor verification subqueries to public catalog RLS policies and added explicit guarded `storage.objects` RLS policies in `0009`. Documented Express DB role (`tailorpath_api` / `BYPASSRLS` vs table policies) in `DATABASE_DESIGN.md` & `SECURITY.md`.
- **Acceptance Criteria:** PGlite test confirms unapproved parent product variants return 0 rows under `authenticated` role.

#### `[P1-BE-01]` Unhandled `ZodError` Returned HTTP `500 INTERNAL_ERROR` (`RESOLVED`)
- **Description & Evidence:** Live `POST /api/v1/cad/templates/princess_blouse_v1/preview` probe with `{"measurementsCm":{"bust_cm":10}}` threw raw `ZodError` in `backend/src/modules/cad/routes.ts:90`, causing `errorHandler.ts` to emit HTTP `500 INTERNAL_ERROR` with stack trace.
- **Resolution:** Mapped `ZodError` to `422 VALIDATION_ERROR` inside `errorHandler.ts` and switched `cad/routes.ts` to `safeParse`.
- **Acceptance Criteria:** Verified in `tests/api/foundation.test.ts` (asserts HTTP `422` & `VALIDATION_ERROR`).

#### `[P1-BE-02]` CORS Rejections Triggered `500` Before `requestContextMiddleware` (`RESOLVED`)
- **Description & Evidence:** `cors()` ran ahead of `requestContextMiddleware` in `backend/src/app.ts` and passed plain `new Error(...)`, returning `HTTP 500` with `requestId: "req_unknown"`. `app.set('trust proxy', 1)` was also absent, and infra probes/webhooks shared standard rate limiting.
- **Resolution:** Moved `requestContextMiddleware` first, threw `ForbiddenError` on disallowed origins (`HTTP 403`), enabled `trust proxy = 1`, exempted `/health`, `/ready`, and `/webhooks` from `standardRateLimiter`, and hardened `env.ts` production CORS validation (`no localhost` / `*`).
- **Acceptance Criteria:** Verified in `tests/api/foundation.test.ts` & `tests/core/security.test.ts`.

#### `[P1-BE-03]` Worker Held Single DB Transaction Across Handler Execution (`RESOLVED`)
- **Description & Evidence:** `backend/src/jobs/worker.ts:32-53` wrapped `claimNextJob`, `handler(job)`, and `completeJob`/`failJob` in a single `withTransaction()`, holding DB locks/connections across handler work and nesting a second transaction in `inventory.release_expired`. `claimNextJob` also lacked stale-lock recovery.
- **Resolution:** Split `runWorkerTick` into discrete claim, handler execution, and completion/failure phases, and added stale-running lease recovery in `queue.ts`.
- **Acceptance Criteria:** Verified in `tests/core/jobs.test.ts`.

#### `[P1-BE-04]` JWT Verifier Skipped JWKS When Secret Present (`RESOLVED`)
- **Description & Evidence:** `authenticate.ts:28` skipped JWKS whenever `SUPABASE_JWT_SECRET` existed, preventing asymmetric ES256/RS256 token validation when both vars were configured.
- **Resolution:** Prioritized explicit `SUPABASE_JWKS_URL` with pinned asymmetric `['ES256', 'RS256']` algorithms, cleanly falling back to `HS256` secret when no JWKS URL is configured.

#### `[P1-CAD-01]` CAD `onFold` Dead Ternary & Frontend/Backend Formula Divergence (`RESOLVED`)
- **Description & Evidence:** `backend/src/modules/cad/engine.ts:100-101` contained identical ternary branches (`p.onFold ? p.widthCm : p.widthCm`), and `frontend/src/features/cad/patternEngine.ts` omitted sleeves on `straight_kurti_v1`, hardcoded `78.4%` efficiency, reused Princess Blouse math for `classic_shirt_v1`, and failed to validate or sync measurement units cleanly in `studio/cad.tsx`.
- **Resolution:** Unified strip-packing math (`p.onFold ? p.widthCm * 2 : p.widthCm` unfolded full single-layer estimate), added sleeve & dynamic estimator parity in `patternEngine.ts`, created dedicated `classic_shirt_v1` experimental piece block, and added inline field validation + unit sync in `studio/cad.tsx`.

#### `[P2-DB-01]` Schema Relational & Uniqueness Gaps (`RESOLVED`)
- **Description & Evidence:** `0001` lacked FK on `profiles.last_active_workspace_id` and single-default-address uniqueness per user; `0002` lacked uniqueness on active `(inventory_id, order_id)` reservations.
- **Resolution:** Added `profiles_last_active_workspace_fkey`, `idx_addresses_single_default_user`, and `idx_inv_reservations_unique_active`, and rebuilt `backend/schema.sql`.

#### `[P3-DB-01]` Documented Deferred Schema Refinements (Slice 4 / Slice 5)
- `booking_assignments` (`0003`) prevents exact `scheduled_slot_start` duplicates via partial unique index; full overlapping time-range exclusion (`EXCLUDE USING GIST` on `tstzrange` + `btree_gist`) is deferred to Slice 4 once target Postgres extension availability is verified.
- `invoices` (`0004`) should add optional `service_booking_id` / `institutional_quote_id`, invoice `status`, and per-tailor atomic sequence incrementing during Slice 4/5.
- `orders` monetary decomposition (`subtotal - discount + shipping + tax`) depends on finalized inclusive vs exclusive GST pricing policy before adding a rigid DB `CHECK`.

---

## 3. Readiness Notes (Phase 01 -> Phase 02 Gate)

- **Foundation Verified Locally:** Strict TypeScript, ESLint, `vitest` (16/16), `jest` (12/12), Web/Android bundles, `expo-doctor` (20/20), PGlite schema/RLS/transaction tests, and headless Chrome visual checks passed after all hardening edits.
- **External Prerequisites Before Live Slices:** Provisioning managed Supabase project + credentials, confirming unresolved product policies (`IMPLEMENTATION_ROADMAP.md`), and running `psql` against managed PostgreSQL to verify native `storage.objects` & GoTrue integration.
