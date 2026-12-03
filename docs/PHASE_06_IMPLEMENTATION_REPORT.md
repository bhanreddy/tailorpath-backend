# TailorPath Phase 06 implementation report

## Readiness verdict

**NOT READY for Phase 07.** The local Studio operates against real API handlers and PostgreSQL. Branch permissions, approved billing operation, managed provider verification and several full-ERP workflows remain incomplete. Phase 07 cutting geometry was not started.

## 1. Audit and previous-phase readiness

TailorPath has separate backend and frontend repositories. The backend already contained the initial Studio tables, organization membership, verification, private Storage conventions, durable jobs and the commerce ledger. The frontend Studio was a fixture-driven workspace. Existing marketplace, commerce and technician code was preserved.

Phase 03–05 underwent local regression against the Phase 06 schema and each domain's real PostgreSQL harness. The Phase 05 harness exposed a pre-existing capture-first expiry race. Migration 0041 preserves the cancelled booking state when a late payment is captured after the hold expires and retains the refund-reconciliation flow. The existing deployment gaps persist, including hosted Supabase configuration, real Razorpay and carrier callbacks, settlement or payout operation, service notifications and statutory invoice readiness. Local fixture success does not establish provider readiness.

## 2. Database and API architecture

Migrations 0033–0040 extend the established Studio tables and add garment history, business price lists, designs and private references, separate custody and stock allocations, goods receipts, manual receipts, document snapshots, quote revisions and scoped alerts. The checked-in schema was regenerated. OpenAPI was exported, and generated frontend types were refreshed.

The API resolves user, active organization and business before returning records. Commands use business-specific permission checks and locking in PostgreSQL. Direct authenticated and anonymous SQL access is restricted. Query cache keys include user and organization. Core mutation APIs use optimistic versions, UUID idempotency keys or a unique source record, depending on the operation. See [API contracts](API_CONTRACTS.md) and [Studio architecture](TAILOR_STUDIO_ARCHITECTURE.md).

## 3. Studio functionality and completion matrix

- **Workspace and security — implemented, integrated and locally verified.** Approved tailoring and boutique organizations get Studio workspace access. Scoped permissions cover CRM, measurements, orders, production, assignments, calendars, inventory, designs, settings and finance. Same-user organization switching and employee financial isolation were exercised locally. Independent branches, branch-level data scope and granular setup UI for custom roles remain open.
- **CRM — integrated.** Create, search, edit, archive and view recent orders and appointments. A customer needs no TailorPath account. Version checks, workspace isolation and phone uniqueness are enforced. Duplicate merging, extended profiles and exports remain open.
- **Measurements — implemented and verified.** Garment templates and exact decimal or fractional readings in in, cm and mm. Original inputs, canonical units and template revisions are retained. A confirmed order continues to use its original measurement after further revisions. Legacy measurement records require a structured revision before reuse on a new order.
- **Garment orders and designs — integrated.** Different garments can coexist in a single order with a price snapshot and distinct measurements, stages and design reference. The connected composer supports design, instructions, additions and discounts. Private image upload and pinned reference authorization were tested with a Storage mock. Reference libraries with richer media, multiple images per version and connected order amendments remain open.
- **Production and staffing — verified on PostgreSQL.** Supported state transitions, reasons, on-hold or cancelled stages, working assignments and parent partial statuses. Five independent assignments were tested. Concurrent versioned updates allowed one winner. Labour estimates, resource planning and signed handover evidence remain open.
- **Calendar and deliveries — integrated.** Consultation, measurement, trial and delivery bookings use the Studio calendar with overlap prevention and versioned completion, missed and cancelled state. Per-garment delivery drives partial and complete fulfillment. Staff calendars, rescheduling workflow and delivery evidence remain open.
- **Business inventory and customer material — tested.** Stock movements and allocations lock affected records. Separate customer custody handles receipt, allocation, use and return while preserving physical business stock. Material allocation has server-side checks before closing garments. Financial costing is not reconciled end to end.
- **Marketplace procurement — verified on PostgreSQL.** A delivered marketplace checkout line can be received into compatible business stock by its purchaser. The frozen quantity is applied once, including under concurrent retry. Organization-owned checkout, supplier records and returns after receipt require further work.
- **Quotations — integrated and tested.** Terms, a validity window and frozen pricing by revision. Sharing and customer decisions are recorded by an authorized team member. Confirmation requires acceptance when a quotation exists. Customer self-service approval, sending and changing the accepted quote remain open.
- **Manual receivables — implemented and verified.** Advances, partial instalments, overpayment protection, duplicate references, balance and reversals use exact minor units. Ledger groups are scoped to the organization. Independently verified digital payments, formal credit notes, refunds and reconciliation with bank/provider records remain open.
- **PDF documents — integrated and locally tested.** Durable private A4 receipt, order statement and operational bill issuance with an immutable snapshot and short-lived authenticated signed links. Local PDF rendering was visually inspected. Hosted private Storage, statutory registration rules, invoice approval, additional production documents, compact print layouts and localized output remain open.
- **Expenses and analytics — integrated.** Paid expense intake, delivered value, collections, reversals, outstanding balances and production counts are live. Profit is unavailable until cost data can be trusted. An order costing process, payment reconciliation, expense file evidence and full financial statements remain open.
- **Notifications and storefront — partial.** Internal assignment notifications and deduplicated scheduled trial, overdue and low-stock alerts use existing infrastructure. Owners can publish name, city and description on an explicit public profile. Consented customer messaging, automated channels, logo and portfolio publication, storefront enquiries and QR sharing remain open.
- **Offline draft — implemented and locally verified.** A basic draft retains one immutable command UUID and minimized references per user, organization and device. Explicit retry is safe. Chrome verified save with connectivity disabled plus restart recovery while API calls were unavailable. The Pixel 9a emulator saved to SQLite, recovered after a process restart with the fixture API disconnected, and created one order after reconnecting and submitting.
- **CAD integration — implemented and tested as a read contract.** An authorized garment exposes the exact immutable measurement and applicable design metadata through a versioned interface. Cutting generation and pattern rendering remain outside this phase.

## 4. Screens and reusable UI

Studio has Overview, Orders, Customers, Studio operations and the existing CAD tab. Customer record, order detail and the composer are stack routes. The offline recovery screen is separate from network-verified Studio navigation. Public tailoring profiles use a guest route. The frontend reuses the existing app header, query and error state, controls, choice chips, cards and action feedback. Only the selected operations section loads its data. See [Studio UX](../../frontend/docs/TAILOR_STUDIO_UX.md) and [screen inventory](../../frontend/docs/SCREEN_INVENTORY.md).

## 5. Verification and acceptance scenarios

- **Historical measurements.** The API tests preserve the exact conversion for `34 1/64 in` and show an older snapshot on the confirmed order after further revisions.
- **Multi-garment production.** PostgreSQL exercised five independently assigned garments and showed partially ready and partially delivered states while four garments remained confirmed.
- **Manual instalments.** API tests record two instalments, reject a repeated transfer reference and reconcile the balance when an instalment is reversed.
- **Customer material.** API tests receive 3 m, allocate and consume 2 m, and return 1 m. Business stock remains 5 m.
- **Offline drafts.** Chrome saved a two-garment draft while disconnected, recovered it with the API blocked and submitted after restoration. Six concurrent retries on PostgreSQL created one order.
- **Employee access.** A production staff account sees its assigned garment. Finance endpoints deny access. Direct authenticated access to private Studio tables is denied.
- **Concurrent production.** Two actors submitted the same garment version. PostgreSQL committed one update and returned a conflict for the other.
- **Procurement replay.** Six receiving calls for a delivered checkout line produced a single goods receipt and 1.500 m on hand.
- **Workspace switching.** The API returns no first-workspace customers after selecting a second workspace, even for a shared owner.
- **Incomplete costs.** The finance API returns a null profit value with an incomplete status.

## 6. Builds, tests and measured performance

- Backend TypeScript build and lint for the touched Studio modules and API tests passed. The final Vitest suite passed 54 tests across 12 files. The PostgreSQL adapters for Studio, marketplace, commerce and services passed the local fixture checks.
- Frontend type checking and lint for the touched Studio code passed. Jest passed 16 tests across three suites. Expo exported web, Android and iOS bundles. Gradle assembled an arm64 fixture-only Android debug APK.
- Chrome verified the integrated owner flow, disconnected draft save and recovery, same-user workspace switching, finance UI restrictions and the guest storefront on mobile, tablet and desktop viewports.
- The final PostgreSQL fixture measured 3.33 ms for two concurrent versioned garment updates. The local Chrome API sample measured 9.4 ms p50 and 16.76 ms p95 server duration across 62 successful Studio requests. These are local measurements with fixture data.

## 7. Files, evidence and deployment dependencies

The main additions are migrations `0033`–`0040`, `src/modules/studio`, the worker integration, organization discovery and permission wiring, PostgreSQL and API tests, and Expo routes and components in `app/studio` and `src/features/studio`. Migration `0041` and the deterministic service harness case cover the late capture regression. Supporting changes include OpenAPI, generated types, schema SQL and the required backend and frontend documentation.

Production acceptance still requires approved business tax registration and document treatment, defined organization-paid procurement, a Studio merchant settlement decision for online payments, hosted Storage and worker verification, consent and external messaging policy, native device acceptance and signed release builds. Managed provider endpoints were not contacted by the local fixtures.

See [browser and PDF evidence](../../frontend/docs/studio-verification/README.md).

### Local verification commands

With a disposable local PostgreSQL server and the development dependencies already installed, run the following from the backend repository.

```sh
pnpm db:build-schema
pnpm build
pnpm test
node --import tsx scripts/export-openapi.ts
STUDIO_TEST_DATABASE_URL='postgresql://local-test-role@127.0.0.1:55438/postgres' node --import tsx scripts/verify-studio-postgres.ts
```

Run `pnpm typegen`, `pnpm typecheck` and `pnpm test --runInBand --no-watchman` from the frontend repository. Expo exports use the desired deployment environment configuration.
