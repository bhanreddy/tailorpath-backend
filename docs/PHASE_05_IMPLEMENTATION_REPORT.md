# TailorPath Phase 05 implementation report

**Phase 06 readiness — NOT READY.** The core service flow works locally from discovery through customer-confirmed repair. Launch verification, statutory invoices, payouts, and the operational gaps below remain open.

## Repository audit and Phase 04 readiness

The backend already had service catalogs, technician records, booking assignments, inspection and quotation tables. It had no service API module. Its uniqueness rule only covered identical appointment starts. The frontend used hardcoded dates, service data, a technician profile and a simulated confirmation. Existing Phase 02 roles and organization verification, Phase 03 stock and catalog, and Phase 04 payment and ledger paths are reused.

The audit reran the previous phase's 42 backend and 16 frontend tests. The Phase 04 real PostgreSQL script also passed on the expanded schema. Managed Supabase and provider verification remain open. The existing product switches and new service switches remain disabled by default. [Phase 04 report](PHASE_04_IMPLEMENTATION_REPORT.md).

## Implemented functionality and boundaries

- **Discovery and pricing.** Live service categories and catalog, shared published machine models, private saved machines, exact PIN eligibility and configured charges. The booking price and commercial policy are frozen by the server. Technician-specific customer selection, geographic radius routing, marketing promotions and configurable travel charges remain open. [Pricing](SERVICE_PRICING.md).
- **Scheduling and matching.** Real recurring and dated availability, blocks, workload, approved skills and coverage, travel buffers, appointment holds, provisional offers, rescheduling, expiry and assisted reassignment. GiST exclusion constraints prevent ranges from overlapping, including distinct start times. Live role and organization membership checks apply to matching and technician access. [Matching](TECHNICIAN_MATCHING.md), [schedule](SCHEDULING_ENGINE.md).
- **Field workflow.** Accepted address access, directions, reasoned no-show and arrival override, hashed one-time arrival codes, per-visit inspection, versioned quotations, guarded repair, follow-up and explicit customer confirmation. Customer and assigned technician can attach private photos within their roles. Live routes, video evidence and advanced visit change orders remain open. [Inspections and quotes](INSPECTION_AND_QUOTATIONS.md), [state machines](SERVICE_STATE_MACHINES.md).
- **Spare parts.** Administrator-approved compatibility linked to marketplace seller offers and existing physical SKU inventory. Quote approval reserves only available qualified business stock. Unavailable stock rejects approval before charging. Confirmed installed parts commit once. Reconciliation of unused parts already paid for, third-party procurement, and supplier returns remain assisted and incomplete.
- **Payments and accounting.** Razorpay through shared Phase 04 adapters, receipt recovery, signed inbox, captured-amount verification, refund requests, balanced journal and periodic reconciliation. Service fees and approved quotes have distinct sources. Frozen commission terms and independently approved internal earnings statements reuse the existing commission and settlement ledger. External provider payout, cash collection, promotional incentives and complete accounting reconciliation remain open. [Service finance](SERVICE_FINANCE.md).
- **Quality and support.** Customer-confirmed warranty, a single open claim, a linked no-charge corrective visit, verified reviews, booking-linked dispute review and an earnings hold. Private support conversations and cohort metrics use persisted data. Service SLA automation, multi-criterion ratings, review moderation and GPS-based utilization remain open. [Warranty](WARRANTY_MANAGEMENT.md), [operations](SERVICE_OPERATIONS.md).
- **Documents.** The worker generates one immutable private completion PDF with inspection, approved line breakdown, capture references and warranty. The operational record is implemented. Individual receipts, a statutory service invoice and e-invoicing remain open pending the approved issuer and accounting policy.
- **Screens.** Service discovery and detail, My Machines, appointment booking, booking history, quote and application recovery, technician jobs and calendar, and administrative operations. Chrome verified the core buyer, technician and administration flow. [UX](../../frontend/docs/SERVICE_MARKETPLACE_UX.md), [technician workspace](../../frontend/docs/TECHNICIAN_WORKSPACE.md).

## Database, API and security

Migrations 0025–0032 extend the existing services tables and introduce exact-range appointments, durable service payment associations, compatibility and reservation references, warranty and case context, authorized earnings, private documents, support and cohort metrics. Shared stock is the only balance authority. Deployment requires PostgreSQL `btree_gist`. Generated `schema.sql`, OpenAPI and frontend API types follow the migrations.

Protected writes take verified actor IDs and use database role and object checks. Direct authenticated booking and protected function access are revoked. A technician's offer includes the PIN without the dispatch address. Payment IDs are validated against the owned booking. Quotes and finished documents are immutable. Private links have a 60-second lifetime. [API contracts](API_CONTRACTS.md#phase-05-services), [architecture](SERVICE_MARKETPLACE_ARCHITECTURE.md).

## Verification

- The final backend suite passed 46 tests across 11 files and the frontend passed 16 tests across three suites. Backend build and both TypeScript and lint checks passed.
- Chrome completed service discovery, signed-in booking, technician acceptance, audited arrival override, inspection, a zero-due quotation, customer approval, and customer-confirmed completion. It also exercised a customer support ticket, an operations reply and the live cohort metrics. Viewports were 390, 765 and 1280 pixels. The fixture used local signed sessions, a restricted database role and real PostgreSQL. [Screenshots](../../frontend/docs/service-verification/).
- In an independent-connection PostgreSQL run two buyers chose different overlapping starts for one technician. One hold won, and one of two simultaneous acceptance attempts succeeded. One run took 12.02 ms. Chrome's first slot lookup took 46.89 ms and booking creation took 43.30 ms in local API logs. These are fixture measurements.
- The independent-connection script rejected a manipulated approval amount, an out-of-stock part, pre-payment repair, replayed arrival verification and direct browser-role access. It verified one installed-stock decrement, one frozen commission allocation and independent approval. A premature no-show claim failed and the later report allowed a new appointment while preserving the original.
- Eight concurrent deliveries of one verified service capture produced one ledger group. Six late-capture deliveries racing expiry produced a cancelled booking and one refund request. A warranty rework added zero new charges. An independently approved 900-paise service refund closed its dispute while the technician statement stayed on hold. The shared refund posting now limits product-order notifications to actual product orders. Phase 04 PostgreSQL regression checks also passed.
- The locally generated A4 report was inspected for exact ₹150.00 labour and ₹14.00 part charges against the ₹164.00 captured payment. [Rendered service record](../../frontend/docs/service-verification/08-service-report.png).
- Web, Android and iOS Expo bundles exported. The arm64 Android debug APK assembled through Gradle. Signed iOS and physical-device release performance remain outside the local evidence.

Run `SERVICE_TEST_DATABASE_URL=<disposable-postgres-url> pnpm exec tsx scripts/verify-service-postgres.ts` from `backend/` to reproduce the concurrency and finance checks. Set `SERVICE_VERIFY_PDF_PATH` to capture its PDF. The script creates and drops a randomly named database.

### Critical scenarios

- **A and B.** Overlapping starts and simultaneous acceptance passed under independent PostgreSQL connections.
- **C and D.** Manipulated quotes and duplicate captures passed the local integrity checks.
- **E and F.** Unavailable parts blocked approval and no-show recovery preserved the original appointment.
- **G and H.** The warranty path created a zero-fee visit, and unauthorized customer and browser-role access was denied.
- **I.** Pending payment state survives reload through the persisted booking and verified provider reference. Actual native app interruption during payment still requires Razorpay Test Mode.
- **J.** Captures arriving after the hold expires did not schedule an appointment. The verified event produced one refund request.

## Release blockers and remaining decisions

- Managed Supabase Auth, migration and role rehearsal, worker configuration, real private evidence and invoice bucket verification, and live signed document reads.
- Approved Razorpay Test Mode and launch accounts, webhook secrets, real mobile payment interruption and recovery, refunds and provider settlement statements. Phase 04's real Shiprocket and payout gaps also remain open.
- Approved labour and part price books, technician coverage and onboarding requirements, no-show and cancellation compensation, warranty exclusions, issuer and GST rules, refund approvals and settlement schedules.
- Provider payouts and bank reconciliation, support SLA automation, marketplace supplier procurement and returns, optional video and live tracking, review moderation and utilization and punctuality metrics.
- Release-device frame tests, production-scale search and appointment load, and weak-network booking and upload verification.

## Files

- Backend service runtime: `src/modules/service/contracts.ts`, `routes.ts`, `reports.ts`. Updated the shared module router, worker, Storage helper and environment configuration. Added migrations 0025–0032, `supabase/fixtures/service.sql`, and `scripts/verify-service-postgres.ts`. The API tests are in `tests/api/services.test.ts`.
- Frontend: `src/features/service/` and customer, technician and administrative service routes. Updated identity workspace navigation, notifications and generated API types. Screenshots are in `docs/service-verification/`.
- Required Phase 05 backend and frontend documentation is linked throughout this report.
