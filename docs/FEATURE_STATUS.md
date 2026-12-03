# TailorPath feature status

## Phase 13 matrix · 1 December 2026

`PLANNED` is a documented capability with no usable flow. `IMPLEMENTED` has code in one layer. `INTEGRATED` joins the required local layers. `TESTED` has passing automated evidence. `VERIFIED` requires an observed result in the declared environment. `BLOCKED` has a specific missing prerequisite. A locally tested feature may still be blocked for production.

| Capability | Expo routes | API paths or tags | Data, permission and provider | Local status and evidence | Production eligibility and remaining work |
| --- | --- | --- | --- | --- | --- |
| System and contract | App shell | `/health`, `/ready`, `/version`, `/openapi.json` | Database health connection | TESTED · foundation smoke, generated API and types | BLOCKED · deployed probes and alert delivery |
| Sign-in, session and onboarding | `/welcome`, `/auth-callback`, `/onboarding` | Auth, Profile | Supabase Auth, Google, Apple, profiles and sessions | TESTED · signed fixture tokens and web welcome | BLOCKED · hosted sign-in, token refresh and device acceptance |
| Profile, addresses, preferences and privacy | `/identity/profile`, `/identity/addresses`, `/identity/preferences`, `/identity/privacy` | Profile, Preferences, Addresses, Privacy | Self-scoped identity and protected deletion | TESTED · identity suite | BLOCKED · retention and full managed erasure |
| Organization and partner onboarding | `/identity/workspaces`, `/identity/organizations/*`, `/identity/partners/*` | Organizations, Partner applications | Membership, roles, invitations, partner documents and Storage | TESTED · lifecycle and scoped read tests | BLOCKED · production partner verification, capability and branch audit |
| Push and notification inbox | `/identity/notifications` | Profile notifications and device routes | Self-scoped notifications, token owner, worker and FCM | TESTED · device ownership and queue checks | BLOCKED · fresh device receipt and iOS provider |
| Catalog, search, collections and product details | `/home`, `/shop`, `/catalog`, `/market-search`, `/product/[id]` | Marketplace discovery, Marketplace media | Approved products, offers, search index and authorized Storage | VERIFIED · localhost browser with synthetic marketplace rows, PostgreSQL search plans | BLOCKED · hosted catalog, image rights and QA |
| Wishlist, recent browsing and preferences | `/wishlist`, `/history`, `/home` | Marketplace customer | Account-bound saves and device guest state | TESTED · API and Jest coverage | BLOCKED · login merge and verified logout on signed devices |
| Seller catalog, stock, pricing, import and moderation | `/identity/vendor/*`, `/admin/catalog/*` | Marketplace seller, CSV imports and administration | Scoped seller and moderation roles, exact numeric inventory, immutable audit | TESTED · marketplace and restricted seller PostgreSQL suites | BLOCKED · hosted import, uploads and operator acceptance |
| Cart, checkout and inventory reservation | `/cart`, `/checkout/*` | Cart, Checkout | Owned cart, idempotency, quotes, inventory, Razorpay and COD | TESTED · last unit, last coupon, expiry. Browser empty cart | BLOCKED · managed checkout UAT and provider approval |
| Fulfillment, returns, invoices and settlement | `/orders/*`, vendor order screens, `/admin/commerce` | Orders, Fulfillment, Returns, Commerce finance and invoices | Buyer and seller scope, independent finance approvals, provider webhooks, Shiprocket | TESTED · local payment fixture, refund and PDF checks | BLOCKED · end-to-end courier, chargeback, provider payout and tax reconciliation |
| Repair discovery and technician booking | `/services`, `/services/book`, `/services/catalog/*` | Services, Scheduling | Service area, appointments, technician eligibility, stock | TESTED · simultaneous reservations, browser service discovery | BLOCKED · rollout coverage, dispatch and real service workflow |
| Service inspection, quotation, work and warranty | `/services/bookings/*`, `/identity/technician/*`, `/admin/service-operations` | Service visits, evidence, parts, quotations, warranty and finance | Assigned technician, buyer approval, private reports, Razorpay, settlement | TESTED · fixture lifecycle and PDF generation | BLOCKED · provider test mode, document storage and policy approval |
| Studio customers, measurements and scoped orders | `/studio`, `/studio/customers`, `/studio/customer/*`, `/studio/order/*` | Tailor Studio | Membership, measurement versions, garment state and jobs | TESTED · scoped data, garment concurrency and draft replay | BLOCKED · branch acceptance, signed device sync and private document workflows |
| Studio materials, quotation and internal finance | `/studio/materials`, `/studio/new-order`, `/studio/finance`, `/studio/settings` | Tailor Studio | Allocations, custody, receipts and reversible entries | TESTED · local exact material and custody checks | BLOCKED · online collection, statutory reporting and reconciliation |
| CAD Reference Panels, versions, markers and exports | `/cutting-cad` | CAD, CAD template governance | Scoped CAD revisions, generated engine, validated geometry and durable jobs | VERIFIED · browser reference workspace and isolated geometry/export tests | Evaluation only · sign off native and physical scale before external production use |
| CAD garment templates | `/cutting-cad`, `/admin/cad-templates` | CAD preview and governance | Experimental templates and approval evidence | BLOCKED · interactive or API evaluation only | BLOCKED · professional review, fitting and physical print per template |
| Local discovery, pickup and store delivery | `/stores`, `/stores/[id]`, `/checkout` | Location, Local storefronts, Store pickup, Local delivery | Branch stock, pickup and delivery policies, optional Mapbox/PostGIS | TESTED · concurrent collection, schedules and private handoff | BLOCKED · managed PostGIS, geocoding, removal and cart provider acceptance |
| Hyperlocal requested tailoring and Studio conversion | `/tailor/*`, `/tailoring/requests/*`, `/tailoring/bookings/*` | Tailoring marketplace, Tailor profiles, Garment logistics | Assigned profiles and quotes, garment-only measurement consent and custody | TESTED · cross-domain exactly-once ERP conversion, revocation and appointments | BLOCKED · scheduled home logistics and payment, managed Storage |
| Short-video discovery, community and moderation | `/learn`, `/videos/*`, `/creators/*`, `/admin/content` | Video discovery, Video community, Video media and operations | Visibility, reports, blocks, storage, provider playback | TESTED · lifecycle fixtures and browser unavailable state | BLOCKED · Cloudflare acceptance, staffed moderation, copyright and native playback |
| Creator publishing, commerce tags and attribution | `/creator/*`, `/videos/[id]`, `/product/[id]` | Creator publishing, Video operations | Creator roles, attachment integrity, commerce attribution and refund adjustment | TESTED · PostgreSQL replay and attribution fixture | BLOCKED · creator earnings, settlement approvals and provider evidence |
| Store purchase reconciliation, entitlements and subscriptions | No complete purchase route | `/digital/*`, RevenueCat webhook | Account-bound provider identity, purchase snapshots, access sources | TESTED · signed fixture events, restore, revocation and Storage denial | BLOCKED · native stores, web billing and statement matching |
| Academy authoring, lessons, assessments and certificates | No complete Academy route | Digital commerce foundation only | Course and access records, private media and teaching contracts | PLANNED for the integrated journey | BLOCKED · curriculum, player, progress, assessment and certificate workflow |
| Digital pattern purchases and CAD import | No complete marketplace route | Digital commerce foundation and separate CAD API | Pattern and license records, entitlement and private file access | PLANNED for the integrated journey | BLOCKED · checkout, licensing, download/import and export authorization |
| Institutional verification, RFQs, awards, POs and samples | `/institution/*` | Institutional procurement, sourcing, orders and size distributions | Institution, supplier, department, confidential bids, approval policy and idempotency | TESTED · PostgreSQL scope, approvals, award and sample gates | BLOCKED · hosted partners and post-sample journey |
| Manufacturing, quality, receipts and invoice matching | Incomplete institution/manufacturing surfaces | No complete set of workflow endpoints | Procurement and manufacturing foundations | PLANNED for the integrated journey | BLOCKED · production, quality, goods receipt, matching and payment |
| Platform operations and Super Admin | `/admin/*` | Administration, Administrative access and domain operator paths | Scoped permissions, verified TOTP, step-up, independent approval and audit | VERIFIED locally · native DB role scenarios and browser fixture MFA and role approval | BLOCKED · hosted MFA, operational ownership, reporting, risk and support tooling |
| Background work and cross-domain events | Affected domain screens | Worker and maintenance scripts | Durable jobs, leases, domain idempotency and outbox records | TESTED · queue completion, reclaims, dead letters and domain replays | BLOCKED · hosted worker failover, monitoring and a general outbox publisher if event delivery requires it |

The exact operation-level source inventory is the [generated API contract](../openapi.json). The [Expo route inventory](../../frontend/docs/SCREEN_INVENTORY.md) and [integration evidence](INTEGRATION_VERIFICATION.md) show routing and tested journeys. [External integrations](EXTERNAL_INTEGRATION_STATUS.md) lists provider activation gates.

## Historical phase records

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
| **Parametric Cutting CAD Engine & Studio Workspace** | Phase 07 millimeter engine and stored revisions | Evaluation templates and projects, marker revisions, jobs, downloads and governance | Reference canvas, revision history and outputs | **READY WITH CONDITIONS** for evaluation | Garment drafting, managed release, physical print and native release profiling remain open. |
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

## Phase 03 marketplace implementation

The Phase 01 marketplace prototype row is superseded by the [Phase 03 report and completion matrix](PHASE_03_IMPLEMENTATION_REPORT.md). The marketplace now uses Express and PostgreSQL for discovery, pricing, vendor stock, moderation, account saves and store listings. Checkout and payments remain gated. Managed Supabase and representative signed-device verification are separate release gates.

## Phase 04 commerce update

- Integrated and locally exercised. Guest and signed-in cart, multi-vendor pricing, quote confirmation, SKU reservation, COD checkout, customer order detail and scoped operational reads.
- Implemented with local fixture evidence. Provider payment intent and receipt recovery, signed-webhook processing, partial refunds, COD remittance, balanced ledger, immutable invoice PDF and settlement preparation with independent approval.
- Implemented paths requiring additional staging verification. Razorpay live Test Mode, buyer resume through native Checkout, real courier tracking, managed Storage PDF publishing and managed Supabase roles.
- Remaining release work. Provider payouts, complete statutory accounting, carrier booking and reverse logistics, physical release performance and the open items in the [implementation report](PHASE_04_IMPLEMENTATION_REPORT.md).

## Phase 05 service marketplace

Implemented service catalog, appointment booking, private technician assignment, inspections, exact quotation approval, SKU reservation, work confirmation, warranties, customer disputes, reviews, technician statements and service PDF generation. Chrome and disposable PostgreSQL verification cover the core lifecycle. Managed provider, Storage, Auth and representative device release checks remain open. [Phase 05 implementation report](PHASE_05_IMPLEMENTATION_REPORT.md).

## Phase 06 Tailor Studio

- Integrated in this branch — workspace settings and permissions, private CRM, exact measurement revisions, multi-garment orders and stage assignments, calendar, inventory and customer custody, delivered marketplace receipt, quotations, manual receipts and reversals, expenses, operating totals, scoped alerts, offline basic drafts, a basic public profile and CAD context.
- Integrated with local verification — immutable PDF snapshots, durable queue, A4 renderer and authorized link boundary. Managed private Supabase Storage and hosted worker operation need staging verification.
- Pending — branch isolation, comprehensive CRM and design version management, statutory invoices, approved digital payments, verified profitability, advanced procurement and accounting, multilingual and native device acceptance.
- Phase 07 verdict — NOT READY. See [the consolidated report](PHASE_06_IMPLEMENTATION_REPORT.md).

## Phase 07 Cutting CAD

- **CAD engine and Reference Panels v1** · READY WITH CONDITIONS for geometric evaluation.
- **Mobile CAD workspace** · READY WITH CONDITIONS for the implemented reference workflow.
- **Fabric marker planning** · READY WITH CONDITIONS for bounded evaluation markers with a validated revision.
- **Export engine** · READY WITH CONDITIONS for dimensionally verified evaluation documents.
- **Basic fitted blouse, legacy garment previews and production cutting** · NOT READY.
- **Phase 08** · NOT READY under the Phase 07 completion criteria.

See [Phase 07 implementation report](PHASE_07_IMPLEMENTATION_REPORT.md).

## Phase 08 Hyperlocal commerce and tailoring

- **Locally verified** — GPS-denied web discovery by PIN, radius and opening-hour rules, branch-stock isolation, concurrent stock allocation, collection-code replay, pickup slot capacity and rescheduling, local delivery repricing and expiry, competing quote acceptance, exactly-once Studio conversion, garment-only consent, appointment conflicts and fabric custody.
- **Implemented and integrated** — store and city-based tailor discovery, optional Mapbox adapter and store map, partner branch hours, pickup and store-run local fulfillment, private request attachments, immutable quotes, linked booking tracking, published Studio services and moderated portfolio and review paths.
- **Conditional** — PostGIS on the deployment database, hosted Supabase Storage and OTP, live Razorpay and refund processing, Mapbox credentials and activation, a signed native release and representative-device profiling.
- **Open** — online tailoring advance, balance, commissions and settlements. Third-party and scheduled local delivery, partial pickup, and end-to-end external fulfillment. Home and branch-aware self-service appointments, complete service zones, and related native acceptance.
- **Phase 09 readiness · NOT READY.** [Implementation report](PHASE_08_IMPLEMENTATION_REPORT.md).

## Phase 09

| Area | Current state |
| --- | --- |
| Media ingestion and processing | Implemented and verified with PostgreSQL and interrupted local TUS. Cloudflare is unverified. |
| Native video feed | Implemented and Android bundle exported. Browser progressive playback verified. Physical-device performance remains open. |
| Creator, community and moderation | Drafts, roles, reactions, comments, reports, blocking, moderation and takedown exercised locally. Production staffing, privacy and copyright procedures remain open. |
| Discovery | Eligibility, preferences, search and chronological fallback implemented. Production ranking and load remain unverified. |
| Video commerce | Public associations and existing catalog paths integrated. Native PostgreSQL verified checkout attribution and partial refund replay. |
| Creator monetization | Creator commissions and payouts disabled. Campaign, agreements and settlement policy remain open. |

Overall Phase 10 readiness is NOT READY. See [Phase 09 verification](PHASE_09_IMPLEMENTATION_REPORT.md).

## Phase 10A digital commerce foundation

- **READY WITH CONDITIONS for backend integration**. Native PostgreSQL verifies store offer gating, webhook retry, account binding, provider snapshot reconciliation, independent access sources and direct Storage isolation with a local provider fixture.
- **NOT READY for paid release**. Apple and Google native checkout and sandbox integration, web digital checkout, managed provider and Storage evidence, and financial statement reconciliation remain open. Store sales default to disabled.
- **NOT READY for Phase 11**. Academy course management and learning, assessments, certificates, pattern licensing, CAD imports, digital creator earnings and offline learning have not passed their phase gates.

[Phase 10 implementation report](PHASE_10_IMPLEMENTATION_REPORT.md)

## Phase 11 institutional commerce

- **READY WITH CONDITIONS** for server-side institutional verification, scoped requisition approvals and budgets, confidential sourcing, award allocation, aggregate size CSV and core purchase order and sample workflows. Verified on disposable native PostgreSQL.
- **NOT READY** for institutional launch. Contract changes, private individualized measurements, production release, material planning, production quality, goods receipt, invoice matching, settlement and full buyer and supplier workspaces remain open.
- **Phase 12 · NOT READY.** [Phase 11 report](PHASE_11_IMPLEMENTATION_REPORT.md)

## Phase 12 administrative foundation

The historical Phase 01 matrix above describes the original audit. Current administrative routes are backed by domain services and are gated by server-enforced MFA and explicit permissions.

- **Verified locally** — independent administrative role changes, immutable request terms, expiry, concurrency, permission revocation, contact masking, scoped organization projections, and restricted seller fulfillment continuity.
- **Tested with provider fixture** — refund approval binding and idempotent recovery after a lost provider response. Managed payment and payout release remain open.
- **Integrated** — Expo administrative verification and role management, existing commerce and partner tools, and the generated API contract.
- **Blocked for production** — managed Supabase sessions and MFA acceptance, external financial reconciliation, approved operational policies, and representative native verification.
- **Incomplete** — full partner capability registry, cross-domain supervision, centralized support and risk queues, versioned CMS and feature flags, reporting, platform jobs and third-party integration health, and enterprise desktop workflows.

See the [Phase 12 implementation report](PHASE_12_IMPLEMENTATION_REPORT.md) for verification and separate readiness verdicts.
