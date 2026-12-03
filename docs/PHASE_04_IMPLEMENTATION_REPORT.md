# TailorPath Phase 04 implementation report

**Phase 05 readiness — NOT READY.** A substantial Phase 04 commerce flow is implemented and runs locally. Production activation depends on managed staging, merchant verification, carrier and payout operations, and statutory sign-off. Phase 05 has not started.

## Starting point and Phase 03 readiness

The two Git repositories already contained Phase 03 marketplace work, with exact offer pricing, location-specific SKU stock, seller workspaces, catalog APIs and Expo routes. The legacy order reservation routine operated on earlier offer-level balances. Earlier payment and logistics adapters did not provide a complete checkout. The Phase 03 report recorded passing local application, database and bundle checks, and open managed Supabase Auth, Storage and physical-release performance gates. Those release gates remain open. The work preserved the existing marketplace and added an independently gated checkout using SKU and warehouse stock. [Phase 03 report](PHASE_03_IMPLEMENTATION_REPORT.md).

## Implemented and tested

- **Cart and pricing.** Device-local guest cart, signed-in cart, idempotent merge, saved lines, reorder, seller groups and scoped coupons. PostgreSQL revalidates and freezes the commercial snapshot before creating orders. Integer INR minor units and exact decimal quantities are preserved. Discount and delivery splits sum exactly to the customer total. GST is inclusive. [Cart and pricing rules](CHECKOUT_ENGINE.md).
- **Checkout and inventory.** A customer quote requires an owned address, configured PIN tariff and sufficient current SKU stock. Confirmation creates a parent and vendor orders, stock holds and durable payment instructions in one transaction. It serializes the last-unit and late-capture race. [Architecture](COMMERCE_ARCHITECTURE.md), [reservation guarantees](INVENTORY_RESERVATIONS.md).
- **Online payment.** Implemented Razorpay order creation, deterministic receipt lookup after a lost response, independent callback verification, signed raw-byte inbox, webhook dispatch, late or duplicate capture review and bounded refunds. Scheduled reconciliation retries eligible work and exposes exceptions. Local verification used fixture transport and signed fixtures. Real Razorpay Test Mode and native payment recovery remain open. [Payment operations](PAYMENT_ARCHITECTURE.md).
- **COD and fulfillment.** Configured COD opens a placed order with pending collection. Seller scope is enforced for packaging and actual AWB handover. Collection and remittance require evidence reviewed by independent finance users. Buyer, seller and admin views use derived states. Approved tariff and manual logistics are locally exercised. Shiprocket's on-demand read-only adapter is implemented and awaits account verification. [Order states](ORDER_STATE_MACHINES.md), [logistics](LOGISTICS_INTEGRATION.md).
- **Returns and refunds.** Per-line prepack cancellation with exact release and refund, return eligibility checks, inspection, replacement dispatch with a stock deduction and recorded delivery, and approved partial refunds. The refund limit and replay handling passed independent-connection checks. Native and carrier replacement flows still need a staging walkthrough. [Returns](RETURNS_AND_REFUNDS.md).
- **Finance.** Immutable balanced journal, dated commission rules frozen per purchased line, proceeds net of processed refunds, settlement preparation and independent internal approval, and seller statements. Vendor money movement, payout reconciliation, and additional statutory postings remain open. [Ledger](FINANCIAL_LEDGER.md), [vendor settlements](VENDOR_SETTLEMENTS.md).
- **Invoices and credit notes.** Approved seller issuer, frozen billing, shipping and tax fields, numbered immutable documents, PDF worker and short-lived private downloads. A fixture invoice was generated, visually checked and verified against the order values. Managed Storage and legally approved production issuance remain open. [Invoice architecture](FINANCIAL_LEDGER.md).
- **Reviews, support and notifications.** Verified reviews require a delivered purchase. Buyer support creates an order-linked ticket. Commerce uses existing notification and Android push infrastructure with order links and durable jobs. Delivery to real devices and support/review operational tooling remain to verify.
- **Application surfaces.** Guest and customer cart and checkout, payment resume, order tracking, cancellation and return details, seller orders and settlement statements, and administration. The browser exercised customer checkout and rendered seller and administration layouts. Several specialist configuration and finance commands are available through authenticated APIs. [Frontend UX](../../frontend/docs/COMMERCE_UX.md).

## API and database changes

Migrations 0017–0024 add commerce rules and constraints across existing cart, checkout, orders, payment, stock, returns, invoice and financial tables. They preserve the original Phase 03 schema through additive changes and compatible type expansions. The matching generated artifacts are `backend/schema.sql`, `backend/openapi.json` and `frontend/src/types/api.generated.ts`.

Customer endpoints cover cart, checkout, orders, returns, reviews, support and document downloads. Seller endpoints cover scoped order reads, fulfillment actions, return operations and settlement statements. Platform endpoints cover provider events, configured tariffs and coupons, order operations, exceptions, refund approvals, issuer and document controls, commission policies, COD and settlement approvals. [API paths and contracts](API_CONTRACTS.md#phase-04-commerce), [generated OpenAPI](../openapi.json), [security and grants](COMMERCE_SECURITY.md).

## Verification evidence

- Backend build, TypeScript and lint passed. The suite passed 42 tests in 10 files. Frontend TypeScript and lint passed. The suite passed 16 tests in three files.
- PostgreSQL with independent connections accepted one of two simultaneous last-unit orders. The loser returned insufficient stock and sellable quantity was zero. One isolated two-request run took 14.41 ms. This is local database timing for the fixture.
- Eight concurrent deliveries of a late capture and an expiry attempt resulted in one recorded capture, one refund request, no active holds and a cancelled order. PostgreSQL denied direct checkout data access and forged capture calls under the authenticated browser role.
- Three parallel refund requests against one payment admitted two and rejected the over-limit request. Four deliveries of each approved refund produced one update per refund. Confirmed total was 33,600 paise and the payment stayed partially refunded. Two simultaneous quotes also competed for one coupon use. One claim succeeded, and a subsequent stale cart quote was rejected. The API fixture exercised tampered webhook rejection, ten repeated valid deliveries, a lost provider response, cross-buyer and cross-seller authorization, and cancellation of one vendor without cancelling the other.
- PostgreSQL verified the immutable invoice snapshot, exact invoice totals, independent COD remittance approval, balanced vendor allocation and independent settlement approval. A 0.25-meter replacement committed stock once after two dispatch calls. Its separate fractional refund produced an exact 4,625-paise credit note. Poppler opened a one-page A4 fixture with correct line and tax totals. [Rendered invoice fixture](../../frontend/docs/commerce-verification/08-invoice-fixture.png).
- Expo exported Web, Android and iOS bundles. Gradle assembled the arm64 Android debug APK with the Razorpay library. The Pixel 9a emulator added 0.50 m of fabric and showed the ₹92.50 guest cart. The signed iOS build requires full Xcode. [Android guest cart](../../frontend/docs/commerce-verification/09-android-guest-cart.png).
- Chrome used a disposable signed-in session, a restricted API role and real local PostgreSQL. It exercised product-to-guest-cart, saved-address checkout, a two-vendor COD confirmation and order details at 390 px. It also rendered the seller view at 765 px and administration at 1280 px. The two local quote requests took 17.79 and 21.45 ms in server logs. The confirmation requests took 34.45 and 36.70 ms. Screenshots and timings use disposable development fixtures. [Browser evidence](../../frontend/docs/commerce-verification/).

From `backend/`, rerun the independent-connection tests with `COMMERCE_TEST_DATABASE_URL=<disposable-postgres-url> pnpm exec tsx scripts/verify-commerce-postgres.ts`. The script creates and drops a randomly named test database. Set `COMMERCE_VERIFY_PDF_PATH` to capture the fixture PDF outside the repo.

### Critical acceptance scenarios

- **A, last available item.** Passed with two independent PostgreSQL connections and one successful reservation.
- **B, duplicate provider event.** Passed with HMAC validation, ten valid deliveries and one confirmed capture journal.
- **C, app closes during payment.** Stored state and resume views are implemented. Real native Checkout interruption and resume still require Razorpay Test Mode.
- **D, expiry plus late capture.** Passed with PostgreSQL concurrency. Order remained cancelled and exactly one refund request persisted.
- **E, multi-vendor partial cancellation.** Passed in the authenticated API fixture. The other vendor order remained confirmed.
- **F, repeated partial refunds.** Passed with separate PostgreSQL connections. Over-refund rejected and provider replay produced no additional refund posting.
- **G, seller isolation.** Passed at the HTTP boundary in the authenticated fixture and database access was denied to unauthorised browser roles.
- **H, provider response loss.** Passed with an adapter fixture. The worker recovered the same receipt and made one create call.

## Configuration and remaining release work

- Apply migrations and verify API and worker roles against managed staging Supabase. Configure Auth and the private invoices bucket, and verify real signed Storage upload and download. Keep checkout, COD and invoice switches false outside authorized environments until their respective gates pass.
- Provide Razorpay Test Mode and then approved launch credentials, including webhook secrets and native app setup. Exercise capture, failed/abandoned payment, app kill/reopen, checkout callback, real webhook retries and real refund. Complete charges and settlement reconciliation with provider reports. Provider payouts and Route linked-account integration remain to be built and approved.
- Provide an approved Shiprocket API account and actual AWBs. Configure real delivery tariffs and eligibility, courier remittance and RTO procedures. Carrier booking, labels, pickup requests, reverse booking and automated provider updates remain open. Post-remittance COD return payouts need a separate approved workflow.
- Approve seller of record, bill-to validation, GST classifications and tax treatment, invoice signatures and any IRN requirements, TCS/withholding, payout cycle and adjustment rules. Complete postings for platform shipping, chargebacks, gateway fees and provider settlement statements. Invoice issuer enablement is manual and gated.
- Verify operational support inbox and review moderation workflows, authorization at every staging route, physical release frame pacing and low-bandwidth checkout. Browser breakpoint checks and local SQL timing cannot establish 2G/3G or native release performance.

## Files

- Backend commerce implementation is in `src/modules/commerce/`, `src/integrations/shiprocket.ts`, `src/integrations/registry.ts`, `src/jobs/worker.ts`, existing auth and Storage integration modules, and the eight new migrations. Added invoice rendering dependency, API fixture tests, disposable PostgreSQL verifier, and phase-specific architecture docs.
- Frontend commerce implementation is in `src/features/commerce/`, cart, checkout, order, seller and administration routes, and updated Home, product, Account, notification and workspace entry points. Added Razorpay native dependency, updated generated types, and added browser evidence and support documentation.

<details>
<summary>Phase 04 file inventory</summary>

```text
backend/.env.example
backend/docs/API_CONTRACTS.md
backend/docs/CHECKOUT_ENGINE.md
backend/docs/COMMERCE_ARCHITECTURE.md
backend/docs/COMMERCE_SECURITY.md
backend/docs/DATABASE_DESIGN.md
backend/docs/FEATURE_STATUS.md
backend/docs/FINANCIAL_LEDGER.md
backend/docs/INVENTORY_RESERVATIONS.md
backend/docs/LOGISTICS_INTEGRATION.md
backend/docs/ORDER_STATE_MACHINES.md
backend/docs/PAYMENT_ARCHITECTURE.md
backend/docs/PHASE_04_IMPLEMENTATION_REPORT.md
backend/docs/RETURNS_AND_REFUNDS.md
backend/docs/VENDOR_SETTLEMENTS.md
backend/openapi.json
backend/package.json
backend/pnpm-lock.yaml
backend/schema.sql
backend/scripts/verify-commerce-postgres.ts
backend/src/config/env.ts
backend/src/integrations/registry.ts
backend/src/integrations/shiprocket.ts
backend/src/jobs/worker.ts
backend/src/middleware/authenticate.ts
backend/src/modules/commerce/invoices.ts
backend/src/modules/commerce/operations.ts
backend/src/modules/commerce/payments.ts
backend/src/modules/commerce/routes.ts
backend/src/modules/identity/storage.ts
backend/src/modules/index.ts
backend/supabase/migrations/0017_commerce_cart_and_pricing.sql
backend/supabase/migrations/0018_commerce_checkout.sql
backend/supabase/migrations/0019_commerce_payments_and_fulfillment.sql
backend/supabase/migrations/0020_commerce_returns_and_operations.sql
backend/supabase/migrations/0021_commerce_reconciliation.sql
backend/supabase/migrations/0022_commerce_finance.sql
backend/supabase/migrations/0023_commerce_invoices.sql
backend/supabase/migrations/0024_commerce_returns_and_provider_events.sql
backend/tests/api/commerce.test.ts
frontend/app/(commerce)/cart.tsx
frontend/app/(commerce)/checkout/
frontend/app/(commerce)/orders/
frontend/app/(tabs)/account.tsx
frontend/app/(tabs)/home.tsx
frontend/app/admin/commerce.tsx
frontend/app/admin/index.tsx
frontend/app/identity/notifications.tsx
frontend/app/identity/vendor/orders/
frontend/docs/COMMERCE_UX.md
frontend/docs/PERFORMANCE.md
frontend/docs/SCREEN_INVENTORY.md
frontend/docs/commerce-verification/
frontend/package.json
frontend/pnpm-lock.yaml
frontend/src/features/commerce/
frontend/src/features/identity/navigation.tsx
frontend/src/features/marketplace/detail.tsx
frontend/src/features/marketplace/operations.tsx
frontend/src/providers/AppProviders.tsx
frontend/src/types/api.generated.ts
frontend/tests/components.test.tsx
frontend/tests/setup.ts
```

</details>
