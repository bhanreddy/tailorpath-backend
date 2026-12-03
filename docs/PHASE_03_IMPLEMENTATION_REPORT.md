# TailorPath Phase 03 implementation report

**Phase 04 readiness — NOT READY.** The marketplace is integrated and passes local application and database checks. The release decision still requires a managed Supabase deployment rehearsal, live storage and authentication verification, and representative-device release profiling. Phase 04 purchasing and payment remain gated.

## Repository audit and decisions

The workspace contains two independent Git repositories, `backend/` and `frontend/`. The baseline had eleven migrations, the existing organizations and permission system, Phase 02 partner verification and guest catalog reads, and a fixture-based Expo shopping flow. Stock was tied to individual offers. Phase 02 recorded a release blocker for managed Supabase and signed provider checks. Fresh baseline checks passed 28 backend tests and 12 frontend tests before Phase 03 changes.

Phase 03 extends the established catalogs, seller entities, identity middleware, API response envelopes, Expo Router, and TailorPath design primitives. The compatibility migration retains legacy offer and inventory identifiers and the earlier guest product endpoints. Product publication and the eligibility of current seller offers are evaluated separately. Seller approval provisions a vendor using the organization verified by the existing partner workflow.

## Implementation and verification matrix

| Domain | Implemented and integrated | Verification and remaining work |
|---|---|---|
| Catalog and variants | Dynamic category tree, inherited attribute assignments, normalized values, unique combinations, immutable revisions and duplicate candidate checks. | API suite tests category cycles, validation, duplicate combinations, publication and vendor isolation. Category records survive retirement. |
| Seller workspace | Draft proposals, review feedback, published catalog matching, seller-specific offers, collections, CSV preview and queue, warehouse and store stock. | Browser verified seller draft creation and reload, variant edits, submission, and a recorded stock receipt. CSV preview and transactional worker function passed in disposable PostgreSQL. |
| Pricing and stock | INR paise, exact decimal quantities, threshold tiers, pack and cut-length rules, row locks, sorted transfer locks, idempotency keys, movement ledger, low-stock alerts and sync endpoint. | PostgreSQL independent-connection tests confirmed negative stock rejection, duplicate replay and bidirectional transfer consistency. Fabric and pack price examples passed. |
| Public discovery | PostgreSQL full-text, model and brand matching, trigram fallback, synonyms, cursor pagination, facets, verified-purchase ratings and curated recommendations. | API suite covered search, filters, suggestions, visibility and cursor scope. Query plans measured on 20,004 local fixtures. Multilingual search beyond curated aliases requires separate testing. |
| Media | Private images, upload progress and retry, byte validation, ownership checks, per-variant images, ordering, primary image, moderation, signed delivery and maintenance. | API tests verified that a private image remains unavailable until its own approval and product publication. A Storage adapter test double served successful media calls. Managed Storage upload, signed transforms and scheduled cleanup require staging. |
| Wishlist and history | Guest device persistence and merge, shared optimistic wishlist controls, authenticated saves, price refresh on read, recent products and clearing. | Automated API tests covered idempotency and account isolation. Chrome verified guest wishlist persistence across reload, merge into a signed-in account, and history clearing. |
| Local stores | Verified storefront management, contacts, category, photos, operating hours, PIN/locality search, coordinate-based sorting and SKU location mapping. | API tests covered operating hours and valid paired coordinates. Chrome opened a verified store and read actual location stock. |
| Administration | Review queue, catalog comparison, publication, media decisions, catalog configuration, offer suspension, inventory oversight and audit history. | Browser used a restricted PostgreSQL API role and a disposable operator session to approve a seller proposal and load its public product page. Direct Supabase-style permissions were tested separately from HTTP authorization. |

## Database and API

- `0012_marketplace_catalog.sql` through `0016_marketplace_operational_controls.sql` extend the foundation catalog, offer and stock tables and add attributes, revisions, reviews, SKUs, location mappings, receipts, discovery metadata, analytics and import tables. `schema.sql` and the migrations are synchronized.
- The public API includes marketplace home, categories and brands, product variants and seller offers, exact pricing quotes, related collections, search and facets, signed image resolution, and local stores.
- Authenticated endpoints cover wishlist and history. Vendor endpoints cover catalog drafts, offers, inventory updates, warehouse transfers, stock synchronization, images, imports and collections. Administrative endpoints cover moderation, catalog and homepage configuration, offers, inventory, stores and audit.
- Privileged writes use Zod allowlists, verified workspace identity, SQL authorization checks and audit records. RLS and PostgreSQL grants block direct changes to new marketplace data and prevent reading private seller records and unpublished media.

[Migration map](DATABASE_DESIGN.md#phase-03-marketplace-migration-map) · [API contracts](API_CONTRACTS.md#phase-03-marketplace-api) · [OpenAPI](../openapi.json)

## Frontend and reusable components

Customer routes include TailorPath Home, Shop, nested categories, search, catalog, product detail, collections, wishlist, history and storefronts. Vendor and admin routes use existing workspace navigation. Shared components cover product cards and image galleries, applied filter controls, saved products, product and variant forms, private upload progress and confirmations. Cart remains gated.

Chrome exercised the Home PIN selector at 320 px, guest shopping at 390 px, signed-in wishlist merge at 480 px, seller workflows at 765 px and administration at 1280 px. A separate run recovered from an injected HTTP 503 and redirected an unauthenticated admin deep link. The API returned 403 to a signed-in buyer on an admin route and 304 for an unchanged category response. The tests used Express, PostgreSQL and locally signed disposable accounts. The screenshots contain development data. [Visual evidence](../../frontend/docs/MARKETPLACE_UX.md#visual-evidence)

## Test, build and performance evidence

- The backend passed 38 tests across nine suites. The frontend passed 14 tests across three suites. Both passed TypeScript and lint. Direct RLS and upgrade tests also passed independently across three database suites. The upgrade test preserved offer IDs, SKU linkage and existing stock and reservation quantities.
- Expo web, Android and iOS bundle exports passed. Gradle built the Android development APK. On the Pixel 9a emulator, the app opened the Home screen, browsed the catalog, selected a fabric variant and displayed a live ₹92.50 quote for 0.50 m. The iOS simulator and signed iOS toolchain were unavailable.
- Tablet draft editing and Android currency formatting both failed during initial verification. The final browser run saved and submitted the draft at 765 px. The final Android run displayed whole-rupee and fractional prices after the currency formatter fix.
- PostgreSQL independent-connection tests used 12 concurrent decrements against four units. Four succeeded and eight returned insufficient stock. Eight simultaneous identical retries returned one movement, and eight opposing transfer pairs retained the correct combined inventory.
- On 20,004 PostgreSQL fixtures, five warm `EXPLAIN (ANALYZE, BUFFERS)` runs measured **2.11 ms median** for exact model search, **84.92 ms** for combined category, price and stock filters, and **11.89 ms** for category browsing. Exact model search used a B-tree index and combined search used indexed text matching. These times exclude network transfer.
- The benchmark script can be rerun against a disposable PostgreSQL cluster. It creates and drops its own randomly named database. Run `MARKETPLACE_TEST_DATABASE_URL=<disposable-postgres-url> pnpm exec tsx scripts/verify-marketplace-postgres.ts` from `backend/`.
- A 104-frame Android debug-emulator sample spanning navigation, scrolling and quoting measured **53 ms median**, **97 ms p95** and **70.2% janky frames**. This run used the software-rendered emulator. The release target of 60 FPS remains unverified on a representative physical Android device.

## Files changed

- Backend runtime additions are under `src/modules/marketplace/` and `src/jobs/marketplaceMaintenance.ts`. Existing Express routing, auth, PostgreSQL pool, identity storage adapter, partner integration and job registration were extended.
- Persistence additions include five migrations, the development-only `supabase/fixtures/marketplace.sql`, the generated `schema.sql`, API and RLS tests, a shared Supabase SQL shim and the PostgreSQL benchmark script.
- Frontend additions are under `src/features/marketplace/`, the existing customer route group, `app/identity/vendor/` and `app/admin/catalog/`. The shared workspace routing, app providers and generated API types were updated.
- The requested architecture, catalog, pricing, inventory, search, vendor, API, database, feature-status, UX, screen and performance documentation is linked throughout this report.

## Outstanding release work

- Apply the migrations and verify API and worker grants on managed staging Supabase. Exercise real signed image URLs, image transforms and cleanup, and signed Google authentication on the release builds.
- Enable the existing background worker and schedule `pnpm marketplace:maintenance`. Ensure authorized operators and initial approved catalog photographs are in place. Catalog video publication remains out of the supported Phase 03 upload flow.
- Confirm representative release-device behavior for gallery gestures, media upload under poor transport conditions, and scrolling performance. Checkout still needs transactional allocation and revalidation from the established pricing and inventory contracts.

<details>
<summary>Files created or modified</summary>

```text
backend/.env.example
backend/docs/API_CONTRACTS.md
backend/docs/CATALOG_DESIGN.md
backend/docs/DATABASE_DESIGN.md
backend/docs/FEATURE_STATUS.md
backend/docs/INVENTORY_ARCHITECTURE.md
backend/docs/MARKETPLACE_ARCHITECTURE.md
backend/docs/PHASE_03_IMPLEMENTATION_REPORT.md
backend/docs/PRICING_ENGINE.md
backend/docs/SEARCH_ARCHITECTURE.md
backend/docs/VENDOR_OPERATIONS.md
backend/openapi.json
backend/package.json
backend/schema.sql
backend/scripts/verify-marketplace-postgres.ts
backend/src/config/env.ts
backend/src/database/pool.ts
backend/src/jobs/marketplaceMaintenance.ts
backend/src/jobs/worker.ts
backend/src/middleware/authenticate.ts
backend/src/modules/identity/discovery.ts
backend/src/modules/identity/http.ts
backend/src/modules/identity/organizations.ts
backend/src/modules/identity/storage.ts
backend/src/modules/index.ts
backend/src/modules/marketplace/admin.ts
backend/src/modules/marketplace/contracts.ts
backend/src/modules/marketplace/customer.ts
backend/src/modules/marketplace/imports.ts
backend/src/modules/marketplace/media.ts
backend/src/modules/marketplace/public.ts
backend/src/modules/marketplace/repository.ts
backend/src/modules/marketplace/routes.ts
backend/src/modules/marketplace/workspaces.ts
backend/supabase/fixtures/marketplace.sql
backend/supabase/migrations/0012_marketplace_catalog.sql
backend/supabase/migrations/0013_marketplace_operations.sql
backend/supabase/migrations/0014_marketplace_discovery.sql
backend/supabase/migrations/0015_marketplace_workspaces.sql
backend/supabase/migrations/0016_marketplace_operational_controls.sql
backend/tests/api/marketplace.test.ts
backend/tests/database/marketplaceRls.test.ts
backend/tests/database/marketplaceUpgrade.test.ts
backend/tests/helpers/pgliteDb.ts
backend/tests/helpers/supabase-shim.sql
frontend/app/(commerce)/cart.tsx
frontend/app/(commerce)/catalog.tsx
frontend/app/(commerce)/collection/[id].tsx
frontend/app/(commerce)/history.tsx
frontend/app/(commerce)/market-category/[slug].tsx
frontend/app/(commerce)/market-search.tsx
frontend/app/(commerce)/product/[id].tsx
frontend/app/(commerce)/stores/[id].tsx
frontend/app/(commerce)/stores/index.tsx
frontend/app/(commerce)/wishlist.tsx
frontend/app/(tabs)/home.tsx
frontend/app/(tabs)/shop.tsx
frontend/app/admin/catalog/[id].tsx
frontend/app/admin/catalog/index.tsx
frontend/app/admin/index.tsx
frontend/app/identity/vendor/[id].tsx
frontend/app/identity/vendor/collections.tsx
frontend/app/identity/vendor/imports.tsx
frontend/app/identity/vendor/index.tsx
frontend/app/identity/vendor/inventory.tsx
frontend/app/identity/vendor/offers.tsx
frontend/app/identity/workspace.tsx
frontend/docs/MARKETPLACE_UX.md
frontend/docs/PERFORMANCE.md
frontend/docs/SCREEN_INVENTORY.md
frontend/docs/marketplace-verification/00-home-320.png
frontend/docs/marketplace-verification/01-shop-390.png
frontend/docs/marketplace-verification/02-search-filters-390.png
frontend/docs/marketplace-verification/03-product-390.png
frontend/docs/marketplace-verification/04-vendor-765.png
frontend/docs/marketplace-verification/05-inventory-765.png
frontend/docs/marketplace-verification/06-admin-1280.png
frontend/docs/marketplace-verification/07-android-home.png
frontend/docs/marketplace-verification/08-android-quote.png
frontend/src/design-system/primitives/AppInput.tsx
frontend/src/design-system/primitives/Surface.tsx
frontend/src/features/identity/GuestDiscovery.tsx
frontend/src/features/identity/media.ts
frontend/src/features/identity/workspaces.ts
frontend/src/features/marketplace/admin.tsx
frontend/src/features/marketplace/api.ts
frontend/src/features/marketplace/collections.tsx
frontend/src/features/marketplace/components.tsx
frontend/src/features/marketplace/customer.tsx
frontend/src/features/marketplace/detail.tsx
frontend/src/features/marketplace/discovery.tsx
frontend/src/features/marketplace/operations.tsx
frontend/src/features/marketplace/saved.ts
frontend/src/features/marketplace/seller.tsx
frontend/src/features/marketplace/storeAdmin.tsx
frontend/src/providers/AppProviders.tsx
frontend/src/types/api.generated.ts
frontend/tests/marketplace.test.ts
```

</details>
