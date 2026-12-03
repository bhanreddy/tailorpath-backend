# Golden-path and integration verification

**1 December 2026 · isolated PostgreSQL and browser**

All nine existing domain runners passed on disposable PostgreSQL 17.12 after migration `0068`. PostgreSQL 18.3 was also used for an earlier domain run and the queue performance and restore drill. Auth, Storage and provider fixtures isolate the tests from customer systems. [Runner](../scripts/verify-postgres.mjs) · [Results](phase13-verification/postgres17-suites.txt)

| Journey | Verified segment | Release blocker |
| --- | --- | --- |
| A · Physical commerce | Catalog and product screenshots, active cart backend, SKU reservation, capture, seller fulfillment, pickup and refund ledger fixtures | Actual Razorpay Test Mode, courier integration, complete return flow and signed device checkout |
| B · Technician services | Contending booking, technician acceptance, inspection, immutable quotation, work, fixture payment, warranty and report | End-to-end native booking, dispatch, provider payment and private Storage |
| C · Tailor Studio | Scoped customer and measurements, garment contention, exact materials, durable documents and one receipt across replays | Signed-in UI, branch and staff matrix, payment acceptance, production accounting |
| D · Cutting CAD | Guest reference workspace, measured geometry, revision and nesting/export tests | Real garment block, professional fitting, printer scale, integrated native order-to-export |
| E · Hyperlocal tailoring | Confidential quotes, one ERP conversion, scoped measurements, appointment and custody, partial garment delivery | Hosted branch/storage/geo configuration, private workflows and commercial payout |
| F · Video commerce | Concurrent provider fixture events, one processing commit, offer association, order/refund attribution, takedown | Cloudflare signature and delivery sandbox, native playback and moderated creator operations |
| G · Academy | Store entitlement foundation with a provider fixture | Course authoring, training media, assessment and certification |
| H · Digital pattern | Cross-account restore denial and entitlement state transitions | Real offer, licensed import/download, valid CAD export and store billing |
| I · Institutional | Buyer/vendor onboarding, confidential bids, awards, PO approval, supplier acceptance and samples | Manufacturing release, inspection, receipt, invoice match and payment |
| J · Platform operations | MFA and scoped admin roles, maker-checker, role revocation, audit masking and refund approval binding. Browser fixture ran the role request, independent review and execution | Hosted OAuth and TOTP, support escalation, monitored media and reconciliation |

## Event delivery and failure recovery

Database changes and their durable jobs stay within the domain transaction where established by each migration. Commerce, service, digital, video, Studio, institutional expiry and pickup use the existing worker. Replay and queue lease regression evidence is linked above. The general outbox currently stores events. A standalone publisher and independent subscriber delivery guarantees are unverified. [Outbox](../src/events/outbox.ts) · [Worker](../src/jobs/worker.ts) · [Job tests](../tests/core/jobs.test.ts)

The institutional runner sets the fixture rate limit to 500 because its single loopback client exceeded the default while completing the suite. The application default remains 120 requests per configured window. This is a correctness run with fixture configuration.
