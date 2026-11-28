# TailorPath Master Feature Status Matrix (Phase 01 Audit)

Strict accounting comparing the Master TailorPath Specification against actual repository state after Phase 01 Hardening. Development fixtures (`frontend/src/features/devFixtures/prototypeFixtures.ts`) are explicitly labeled and **never** counted as integrated backend features.

## Status Definitions
- **Verified:** Implemented cleanly, automated tests pass, and runtime/visual/DB behavior verified after final edits.
- **Tested:** Covered by passing automated tests in isolated runtime (e.g., PGlite / Jest / Supertest) with external dependencies mocked/omitted.
- **Implemented:** Concrete code present and typechecked, pending full runtime/integration wiring.
- **UI prototype only:** Interactive screen backed strictly by isolated client dev fixtures (`prototypeFixtures.ts`), gated cleanly behind `IS_DEV_FIXTURES_ACTIVE`.
- **Database implemented:** PostgreSQL tables, constraints, indexes, triggers, and baseline RLS exist in `backend/schema.sql`; domain Express API not yet built.
- **Blocked:** Depends on missing host tools or live external credentials/services.
- **Architecturally planned / Not implemented:** Documented in docs/roadmap for Slices 1–13; no runtime module yet.

---

## Domain Feature Matrix

| Domain / Feature | DB Schema | Backend API | Frontend UI | Overall Status | Evidence / Missing Work |
|---|---|---|---|---|---|
| **Platform System & OpenAPI** (`/health`, `/ready`, `/version`, `/openapi.json`, `api.generated.ts`) | N/A | Implemented | Implemented | **Verified** | Live HTTP API verified + Zod 422 + CORS 403 + `openapi-typescript` consumed in `apiClient.ts`. |
| **Database Core Schema, Seeds, Ledger & Atomic Stock Locks** (`139` tables, ₹50 rule, RLS) | Implemented | SQL Functions Ready | N/A | **Tested** (Blocked for live Supabase) | Validated in PGlite (16 backend tests passing). Managed Supabase `psql` / GoTrue / `storage.objects` execution awaiting live DB. |
| **Background Job Queue & Outbox** (`claimNextJob`, `runWorkerTick`, `outbox_events`) | Implemented | Implemented | N/A | **Tested** | Enqueue, claim, retry, stale lease reclaim, `runWorkerTick`, and outbox tested in PGlite (`tests/core/jobs.test.ts`). |
| **Auth Session Context & Multi-Tenant Workspace Guard** (`/auth/session`, `/auth/workspace/validate`) | Implemented | Implemented | Infrastructure Only | **Tested** (Live OAuth **Blocked**) | JWT middleware, chunked `SecureStore`, and cross-org RBAC isolation tested. Live Google/Apple OAuth exchange + onboarding in **Slice 1**. |
| **Parametric Cutting CAD Engine & Studio Workspace** (`princess_blouse_v1`, `straight_kurti_v1`, `classic_shirt_v1`) | Implemented | Implemented (`/cad/templates*`) | Implemented (`studio/cad`) | **Verified** (Exports **Not implemented**) | Deterministic geometry, bounds validation (`422` API + inline UI errors), unit sync, Skia pinch/pan + Web SVG verified. Tiled A4 PDF/DXF worker exports in **Slice 6**. |
| **Design System, 19 Primitives, Dark Mode, ErrorBoundary & 4-Locale i18n** | `user_preferences` | N/A | Implemented | **Verified** | 12/12 Jest tests, persisted theme/locale/PIN, AA contrast & 44pt targets verified in Web & Android Hermes bundles. |
| **Multi-Vendor Marketplace & Cart** (Home, Shop, Catalog, Product Details, Cart) | Implemented | **Not implemented** | **UI prototype only** | **UI prototype only** | Fixture-backed (`PROTOTYPE_PRODUCTS`, `cartPrototypeStore.ts`); checkout toast notes Slice 3. APIs planned in **Slices 2–3**. |
| **On-Demand Machine Repair Services** (Discovery, ₹50 rule UI, Guided Booking) | Implemented | **Not implemented** | **UI prototype only** | **UI prototype only** | Tab navigation fixed (`/services` + `/services/book`); confirmation generates prototype ref `TP-SRV-...`. APIs planned in **Slice 4**. |
| **Tailor Studio ERP** (Overview, Orders, Measurement CRM, Staff, Materials) | Implemented | **Not implemented** | **UI prototype only** | **UI prototype only** | Local state stage transitions + fixtures cleanly marked. APIs & tenant sync planned in **Slice 5**. |
| **Short Videos & Reels** (`/learn`) | Implemented | **Not implemented** | **UI prototype only** | **UI prototype only** | FlashList `ReelCell` hardened against autoplay rejections & dynamic container height. Video upload/CDN pipeline planned in **Slice 8**. |
| **Component Gallery** (`/dev/gallery`) | N/A | N/A | Implemented (Dev Only) | **Verified** | Interactive 14-state & token gallery; hidden when `IS_DEV_FIXTURES_ACTIVE=false` or `NODE_ENV=production`. |
| **Web Admin Operations Console** (`/admin`) | Implemented | **Not implemented** | **UI prototype only** | **UI prototype only** | Responsive layout hardened; gated behind `IS_DEV_FIXTURES_ACTIVE` until RBAC Slice 12 APIs connect. |
| **Local Stores, Academy/IAP, Institutional B2B, Partner Centers, Finance Settlements** | Implemented | **Not implemented** | **Not implemented** | **Database implemented / Planned** | Full tables modeled in `schema.sql`; implementation scheduled cleanly across **Slices 7, 9, 10, 11, 12**. |
| **External Integrations** (Razorpay, Route Payouts, Shiprocket, Maps, FCM, WhatsApp, Mux, IAP) | Ledger/Webhook Tables | Adapter Interfaces | N/A | **Sandbox / Blocked** | Adapter contracts defined (`integrations/contracts.ts`); sandbox payment fails closed in prod; live integration requires partner credentials. |

---

## 2. Placeholder & Deceptive Interaction Audit

- Eliminated fake Google/Apple sign-in state transition in `welcome.tsx` (`setGuestMode(false)` removed — missing OAuth credentials now show an explicit inline notice).
- Removed visible `"Dev tip: TAILOR10"` copy from non-dev Cart presentation unless `IS_DEV_FIXTURES_ACTIVE`.
- Gated `dev/gallery.tsx`, Admin prototype queues (`admin/index.tsx`), and sample organization switcher options (`workspaceStore.ts`) behind `IS_DEV_FIXTURES_ACTIVE` so production builds never display mock partner organizations or sample KYC items.
- Replaced home Notification Bell's misleading redirect to `/account` with an explicit empty-notifications feedback toast until Slice 1 notification inbox ships.

## Phase 02 implementation

Phase 02 supersedes the identity, account and administration rows of the Phase 01 matrix. See the [Phase 02 implementation report](PHASE_02_IMPLEMENTATION_REPORT.md) for detailed verification and remaining release gates.
