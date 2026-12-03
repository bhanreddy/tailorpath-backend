# TailorPath Phase 08 implementation report

**Phase 09 readiness · NOT READY.** The implementation delivers locally verified nearby discovery, branch commerce and Studio-linked tailoring. Hosted providers, financial settlement for tailoring and several operational acceptance scenarios remain open. Phase 09 work did not start.

## 1. Initial repository findings

The workspace contains two independent projects, `backend/` and `frontend/`. Both projects had extensive earlier-phase work in progress. The audit covered product requirements, the foundation review, identity and organizations, marketplace stock, checkout and payment jobs, service scheduling, Studio and CAD. The original storefront assumed one store per organization. Its catalog could show price and availability from a different seller. Coordinate discovery sorted by distance and lacked a bounded radius. Studio had private CRM, quotes and per-garment events. No linked customer checkout or garment booking existed for a public request. Request logging included query strings.

## 2. Previous-phase readiness

- Foundation and Phase 02 supply JWT, organization roles, private data access and account-level privacy controls. Hosted identity, storage and phone-provider acceptance remain release checks.
- Phase 03 supplies canonical catalog, seller offers, location balances, stock transfers and adjustments. Phase 04 supplies quotes, inventory holds, signed Razorpay event ingestion, reconciliation, invoices, refunds and settlement approval.
- Phase 05 supplies service scheduling and service-specific payments. Phase 06 supplies Studio CRM, appointments, measurements, production, custody and receipts. This phase adds marketplace connections at those boundaries.
- Phase 07 supplies garment CAD context, revisions and guarded evaluation exports. Production cutting certification remains open under Phase 07 governance. Store, payment and tailoring discovery can operate independently of garment-template approval.

## 3. Geographical architecture

Implemented bounded radius queries in PostgreSQL and optional PostGIS with a partial GiST index. City, locality and PIN search continue without GPS. A branch-configured PIN determines local service area. Browsing distance, road distance/time and delivery eligibility have separate contracts. Residential points are absent from public tailor profiles. [Geolocation engine](GEOLOCATION_ENGINE.md).

## 4. Maps and location provider status

Implemented the optional Mapbox server adapter and a separate Expo store map with public first-party markers, clusters, viewport retention and explicit search. Google Maps and Mappls were evaluated. Geocoding and native or browser map results require configured credentials and release verification. The guest directory runs without external location credentials.

## 5. Local store functionality

Multiple stores per local-store organization, public branch routes, regular and holiday hours, timezone-aware status, branches' own approved stock, directions and sharing. Admin can publish approved branches and configure pickup windows and PIN tariffs. Partner inventory roles can maintain hours. Product review data remains the existing verified product data. Standalone store reviews and storefront QR generation remain open.

## 6. Inventory integration

Branch catalog and checkout use mapped active inventory locations and authoritative sellable quantities. Branch product detail limits eligible offers to the branch. Ordinary shipping and walk-in changes contend on the same balance locks as pickup and local delivery. Inventory moves and checkout preserve the existing movement and reservation history.

## 7. Pickup and delivery workflows

Pickup includes online quote, optional configured slot, reservation, payment capture, readiness, arrival notification, rescheduling, one-time collection verification, expiration and refund initiation. Store-managed delivery prices a checkout from operational hours, coverage, product size, weight, order value, configured tariff, capacity and available stock. Existing shipment records track dispatch and customer receipt. Pay-at-pickup, partial pickup, third-party on-demand local carriers and local delivery schedules remain open.

## 8. Tailor discovery

Public profiles run from owner-published, approved Studio organizations. The directory supports city, specialization, verified review score and configured rate limits. Profiles show reviewed portfolio entries, published rates and moderated customer reviews. Travel radius, home-visit availability, public consultation slots and distance ranking remain open for tailors.

## 9. Custom requests

The existing request records now hold versioned multi-garment drafts, selected recipients and private attachments. Customers can send to up to five recipients, edit before acceptance by reopening the draft, or withdraw. A lightweight device draft can recover garment selection, fit, fabric source and desired date. Private text and attachments go through the server.

## 10. Quotations

Studio quotations have immutable submitted versions and capture priced line items, validity, tax, trials and alteration terms. The customer can compare, clarify, decline and accept. The transaction validates the exact amount and daily capacity, supersedes competing quotes, and allows safe acceptance retries.

## 11. Appointment integration

Authorized Studio staff schedule measurement or trial entries for the linked order through the existing non-overlap rule. Customers see appointments and notifications. Customer self-service appointment booking, address-based home visits, branch capacity and multiple staff schedules remain open.

## 12. Studio order conversion

One accepted quotation links one marketplace request to one existing-style ERP order. The transaction safely resolves the Studio CRM contact by linked identity, requires verified contact consent for new links, creates garment rows and confirms the ERP order. The Studio records identify their marketplace origin. Accidental merge of unverified phone contacts is prevented.

## 13. CAD integration

The existing Studio CAD action receives the confirmed garment and frozen measurement revision, retaining the saved project and export controls. This phase does not certify patterns or expand production CAD permission. The full backend suite exercised the earlier CAD tests.

## 14. Fabric custody and garments

Free Studio-managed pickup is opt-in and limited to its configured PIN. Customer handover and Studio receipt create a durable custody chain and clear the address snapshot at receipt. Customer material is held separately from business stock. Studio requires the garment's allocation before cutting when the accepted line specifies customer fabric. Per-garment completion produces partial ERP delivery states. Courier assignment, delivery schedules and linked multi-parcel garment shipments remain open.

## 15. Financial integration

Online product pickup and local delivery reuse Razorpay capture, refund records, balanced Commerce ledger postings and existing settlement preparation. Local fixture captures and refunds were verified without forwarding external provider requests. Marketplace tailoring uses an explicit zero-advance agreement and displays actual Studio receipts and issued customer documents. Online advances, remaining balance capture, commission and tailor payouts require implementation plus the merchant and settlement decision.

## 16. Database changes

Migrations 0047–0054 extend public geography, storefront branches, checkout fulfillment, reusable Studio quotes, customer bookings, measurement consent, moderated public content and fabric handoffs. Supabase client roles are denied direct access to private marketplace records and commands. The consolidated `schema.sql` is generated from 54 ordered migrations. Testing used isolated PostgreSQL, an embedded PostGIS fixture, and separate browser fixture data. No hosted database migration was applied.

## 17. API endpoints

Versioned geography, public branch and tailor discovery, quote and pickup, delivery tracking, content, tailoring requests and bookings, measurement, fabric, vendor and administrative endpoints are present in the generated OpenAPI document. [API contracts](API_CONTRACTS.md), [OpenAPI](../openapi.json).

## 18. Frontend screens

Explore Nearby, branch storefront, branch-aware product and checkout, customer pickup and local tracking, public tailor profile, saved requests, quotation comparison, garment orders, Studio inbox and moderation are accessible through Expo Router. Existing primary tabs and design tokens are preserved. [Screen inventory](../../frontend/docs/SCREEN_INVENTORY.md).

## 19. Partner and administration

Partner store hours, inventory links, pickup preparation and local dispatch extend existing seller workspaces. Studio supports request handling, portfolio, capacity, measurement and fabric operations and alterations. Admin can configure branch coverage, pickup slots and measured packaging, monitor requests and shipments, and moderate portfolio and review content. Permission checks and database audit events cover sensitive writes.

## 20. Security controls

Existing JWT and active workspace authorization scope every private command. Private images resolve through signed URLs after ownership and active recipient checks. Garment measurement grants are revocable and isolated to the chosen Studio. Quote acceptance and custody links are transactional, client roles have limited grants, and HTTP logs omit coordinates in query strings. Hosted review of PostgREST role deployment and Storage lifecycle still needs evidence.

## 21. Automated tests

- Backend Vitest · 85 passed across 17 suites.
- Frontend Jest · 16 passed across 3 suites.
- The original Commerce PostgreSQL harness also passed its capture, refund, invoice, settlement and client-role checks. The Phase 08 PostgreSQL harness verifies radius and visibility, holiday hours, branch stock isolation, pickup, routing boundaries, payment capture and refund replay, quote and appointment races, authorized reference scope, measurement revocation, fabric custody, partial garments, alterations and portfolio moderation.
- Frontend lint has one existing unused-type warning in the generated CAD declarations. Backend lint and both typechecks pass.

## 22. Concurrency and financial results

- One walk-in stock adjustment and one competing online pickup resolved to one successful allocation. The remaining sellable balance was zero.
- Four repeated capture calls posted one capture. Two simultaneous pickup collection attempts committed the stock once.
- Two expiration calls for an uncollected order released one reservation and created one refund.
- Two checkout confirmations for one scheduled slot shared one winner. The winning order retained its stock hold after moving to a different slot.
- Two competing tailoring quotes produced one ERP order with two garment lines. Four retries returned the same order. A separate overlapping appointment race produced one booking.
- An approved fabric trip recorded four handoff events and one Studio customer-custody receipt. The address was cleared on receipt.

## 23. Build results

Backend TypeScript build, Expo web export and Expo Android JavaScript bundle export passed. Android package signing, on-device installation and iOS release builds are pending.

## 24. Performance measurements

The stock-allocation race took approximately 13–18 ms across local PostgreSQL verification runs. An embedded PostGIS 3.7.0 fixture selected the GiST index for a 3 km search over 14,001 branch rows. The indexed query reported 0.19–0.23 ms of database execution time on the embedded fixture. Those are database fixture measurements. Android frame time, search service p95, network and map load timing, and production throughput remain unmeasured.

## 25. Screenshots and web verification

Chrome at 390 × 844 denied GPS, found shops by manual PIN, opened real branch inventory and a public Studio profile, accepted a quotation and opened the generated ERP-linked booking. The Studio inbox and admin request monitor were also checked in Chrome. Seven screenshots capture these flows. The screenshots use isolated seeded records served by the application API. Hosted photo uploads, provider payment UI, physical handover and native motion were outside the browser fixture. [Screenshots](../../frontend/docs/hyperlocal-verification).

## 26. Files created or updated

- The eight migrations 0047–0054, generated `schema.sql` and `openapi.json`, and the Phase 08 PostgreSQL harness.
- Geography, Mapbox, local fulfillment and tailoring marketplace modules. Existing Marketplace, Commerce, Studio, identity-safe logging and worker integration points.
- Expo store discovery, map, profile, pickup and checkout views, tailoring screens, Studio and admin views, and regenerated API types.
- This report, the ten Phase 08 backend guides, existing feature status and API contracts, frontend UX, screen inventory, performance notes and fixture screenshots.

## 27. External configuration

- Supabase PostgreSQL with managed role grants and PostGIS where available, Auth and verified phone flow, private Catalog and invoice Storage, existing workers and notification credentials.
- Razorpay key ID, secret and webhook signing secret, Commerce checkout flag and separate `PICKUP_CODE_SECRET` of at least 32 characters.
- Optional server `MAPBOX_SERVER_TOKEN`, `MAPS_PROVIDER=mapbox` and independently restricted client `EXPO_PUBLIC_MAPBOX_MAP_TOKEN`.
- Hosted storefront URL and verified app links. A third-party local delivery integration needs an approved provider and credentials.

## 28. Outstanding business decisions

Determine the online tailoring merchant of record, deposit/final balance policy, commissions and payout contracts, payment and invoice treatment, approved terms for partial pickup, and the operating/capacity and dispute procedures for branches and home services. Review provider coverage and licensing for rural release locations.

## 29. Known limitations

Current service zones use PINs and store radius. Tailor location is city-level. Partial pickup, pay-at-pickup, standalone store ratings and QR generation remain open. Local delivery currently uses a measured, store-managed standard service. Customer tailoring does not yet support online charges, direct home visits, multi-parcel logistics or live location. The customer can inspect linked billing documents when issued and the Storage service is configured.

## 30. Remaining release blockers

Managed migration and RLS rehearsal, live Maps and payment provider verification, hosted private uploads and downloads, authorized tailoring settlement, approved local logistics operations, native builds and measured release-device coverage. The supported flows were tested locally with fixture data.

## 31. Feature completion matrix

- **Implemented, integrated and locally verified** — Store and city-based tailor discovery, manual browsing after GPS denial, branch stock, checkout locks, pickup codes and slots, delivery quote revalidation and receipt, quote conversion, ERP appointments, measurement scope, fabric custody and partial garment state.
- **Implemented with conditional verification** — Mapbox geocoding and map, private attachment and document delivery, moderated portfolio and reviews, administrative workflows, background notifications, online product payment and refunds.
- **Open** — Live provider end-to-end operation, online tailoring and settlements, additional fulfillment options, advanced appointment and service-zone coverage, storefront QR and store reviews, and native acceptance.

## 32. Phase 09 readiness

**NOT READY.** Local merchant and garment workflows establish working foundations. Completion still requires the outstanding financial, provider, native and operational acceptance criteria.
