# TailorPath Product Requirements & Domain Specification

## 1. Product Vision

**TailorPath** unifies four traditionally fragmented workflows for the Indian tailoring, garment manufacturing, and fashion entrepreneurship ecosystem:
1. **Vertical B2C/B2B Marketplace** (Flipkart-class discovery, multi-vendor offers, tiered wholesale/retail pricing, PIN-code serviceability, split fulfillment).
2. **On-Demand Sewing Machine Services** (Urban Company-class transparent visit fee, brand/model diagnostics, technician matching, arrival OTP, inspection quotes, digital spare-part approvals, warranties).
3. **TailorPath Studio & Parametric Cutting CAD** (Daily-use Tailor ERP for measurement books, stitching pipeline, staff workload, digital billing + deterministic parametric garment pattern CAD with Skia canvas and true-scale PDF/SVG exports).
4. **Local Commerce, Creator Reels & Academy** (Hyperlocal store click-and-collect, nearby tailor discovery, vertical tailoring video reels with tagged supplies/patterns, structured Academy courses, and B2B institutional uniform RFQs).

---

## 2. User Roles & Multi-Workspace Model

A single authenticated user account (`profiles`) can hold multiple role assignments and switch workspaces seamlessly without creating duplicate accounts:

| Role Key | Scope | Primary Capabilities |
|---|---|---|
| `customer` | Global personal | Marketplace shopping, machine repair booking, local store/tailor discovery, Academy learning, reels |
| `tailor_owner` | Organization (`tailor_business`) | Full Tailor Studio ERP, CAD workspace, staff assignment, billing, digital portfolio, procurement |
| `tailor_staff` | Organization (`tailor_business`) | Scoped access to assigned stitching orders, measurements, or cutting tasks per org permissions |
| `vendor_owner` | Organization (`vendor`) | Catalog SKUs, multi-tier offers, inventory, fulfillment, promotions, payouts |
| `vendor_staff` | Organization (`vendor`) | Order packing, shipment dispatch, inventory updates per org permissions |
| `technician` | Partner profile (`technician`) | Availability, coverage PINs, job acceptance, inspection reports, repair quotes, spare parts, earnings |
| `creator` | Creator profile (`creator_profile`) | Short video publishing, product/pattern tagging, course authoring, pattern licensing |
| `institutional_buyer` | Organization (`institution`) | Bulk uniform RFQs, vendor/tailor quote comparison, milestone invoicing |
| `support_agent` | Platform ops | Ticket triage, order/booking assistance, dispute investigation |
| `content_moderator` | Platform ops | Video/comment/product/review moderation queue |
| `finance_operator` | Platform ops | Refunds, reconciliation, settlement verification |
| `marketplace_ops` | Platform ops | Partner onboarding approval, catalog curation, banners, serviceable areas |
| `admin` | Platform ops | Cross-domain administrative operations with full audit logging |
| `super_admin` | Platform root | Feature flags, commission rules, platform-wide settings, admin role management |

**Security invariant:** Users can never self-assign elevated roles (`admin`, `super_admin`, `finance_operator`, etc.) or bypass partner verification (`vendor`, `technician`, `creator`).

---

## 3. Functional Module Breakdown (Modules A–O)

### Module A — Authentication & Onboarding
- Branded splash + minimal non-intrusive 3-step onboarding (optional skip for guest catalog browsing).
- Native Google Sign-In (`@react-native-google-signin/google-signin`) + iOS Sign in with Apple exchanged via `supabase.auth.signInWithIdToken`.
- Language preference (`en`, `kn`, `te`, `hi`), optional location permission with manual city/PIN fallback, profile completion, DPDP consent capture, organization creation/invitation acceptance, account deletion & data export workflow.

### Module B — Multi-Vendor E-Commerce
- 18+ industry categories: sewing machines, accessories, needles, threads, bobbins, fabrics, linings, zippers, buttons, stones & kundans, embroidery materials, tables, oils/sprays, scissors, measurement tools, craft supplies, spare parts, professional equipment.
- Separated `products` (canonical catalog), `product_variants` (SKUs/attributes), `vendor_offers` (seller-specific price, MOQ, wholesale tiers, shipping terms), and `inventories` (stock & reservations).
- Server-authoritative cart, coupon validation, GST tax calculation, PIN serviceability check, vendor order splitting, return/replacement, and PDF tax invoices.

### Module C — On-Demand Sewing Machine Services
- 10 service categories (inspection, general servicing, domestic/industrial/embroidery repair, motor replacement, electrical repair, parts replacement, installation, preventive maintenance).
- Configurable inspection visit fee (default seeded at `5000` paise / ₹50 via `service_price_rules`, never hardcoded).
- Brand/model/issue capture + photo/video evidence -> serviceable PIN & real technician slot availability -> assignment -> arrival verification -> structured inspection report -> itemized repair quote -> explicit customer approval + payment authorization -> completion OTP -> service warranty record.

### Module D — TailorPath Studio (Tailor ERP)
- Organization-isolated daily ERP: today's queue, due deliveries, pending trials, outstanding balances.
- Customer CRM, versioned measurement templates (blouse, kurti, salwar, shirt, trouser, etc.), stitching order pipeline (`Draft -> Confirmed -> Cutting -> Stitching -> Trial -> Alteration -> Ready -> Delivered`), design reference attachments, staff workload assignment, fabric/trim stock ledger, business expenses, digital invoices/WhatsApp receipts, repeat orders.

### Module E — Cutting CAD & Parametric Pattern Engine
- Initial versioned categories: Women's Blouse (princess/darted), Kurti, Salwar, Shirt, Basic Trouser, Sleeve, Neckline variations.
- Pure TypeScript deterministic geometric engine shared conceptually via versioned formula specs (backend owns canonical templates, validation test cases, and PDF/SVG export worker; frontend runs deterministic preview calculation and renders via React Native Skia).
- Includes canonical cm/inch conversion, dart placement, configurable seam allowances, grainlines, notches, fold markers, fabric yardage estimator (accounting for fabric width, rotation, nap/grain rules), pan/zoom, ruler/grid, undo/redo, version history, and true-scale tiled A4 PDF with calibration square (`10cm x 10cm` / `2in x 2in`). Unverified templates strictly flagged `experimental`.

### Module F — Short Videos & Creator Ecosystem
- Vertical swipe feed (`FlashList` paging), visibility-driven autoplay (active cell only; paused on blur/background), restrained adjacent preloading, likes/saves/comments/follows, tagged marketplace products & CAD patterns, creator analytics, report/block/moderation workflow, background video transcoding & thumbnail job.

### Module G — Offline Stores & Local Supplier Discovery
- City/locality/PIN search + interactive list/map views (works without GPS via manual address/PIN), operating hours, verified badge, store product stock, click-and-collect pickup & local delivery.

### Module H — Tailor Discovery & Custom Tailoring
- Customer-facing nearby tailor & boutique directory, portfolios, specialization pricing, custom stitching consultation/measurement booking, quote approval -> seamless handoff into the accepted tailor's Tailor Studio ERP workspace.

### Module I — TailorPath Academy & Pattern Marketplace
- Structured courses (modules, lessons, progress tracking), downloadable licensed CAD patterns, creator revenue splits, and **platform-compliant digital entitlements** (Apple IAP / Google Play Billing verification for in-app digital purchases on iOS/Android alongside eligible web workflows).

### Module J — Vendor & Technician Partner Centers
- Vendor portal: KYC verification, SKU/offer publishing, bulk CSV catalog import, stock alerts, shipping label generation, return resolution, commission & settlement ledger.
- Technician portal: service coverage PINs, daily availability calendar, job accept/reject, inspection report builder, spare part selection, quote submission, payout summary.

### Module K — Institutional B2B Orders
- Dedicated isolated RFQ workflow for schools, colleges, hospitals, hotels, corporates, uniform suppliers: size breakdown matrices, supplier/tailor bidding, quote comparison, negotiation thread, milestone delivery & bulk GST invoicing.

### Module L — Finance, Commissions & Settlements
- Integer minor units (`bigint` paise, `INR` default) across every monetary column and calculation; zero floating-point arithmetic.
- Immutable `financial_ledger_entries`, payment intent/attempt tracking, raw-body webhook signature verification + deduplication, idempotent mutations, configurable category/partner commission rules, settlement batches, and reconciliation records.

### Module M — Communication & Notifications
- In-app notification center, Expo Push + FCM/APNs, email, WhatsApp Business templates, contextual masked-phone/in-app chat for active orders/bookings/tailoring requests, support tickets, and granular notification preferences.

### Module N — Administration & Operations
- Responsive Expo Router Web workspace (`/admin/*`) protected by backend RBAC & immutable `audit_logs`: KYC approvals, catalog moderation, category/attribute management, service pricing rules, coupons, refunds, settlements, feature flags, home banners, serviceable PINs, dispute resolution.

### Module O — Analytics & Growth
- Event ingestion (`activity_events`, `analytics_events`) and SQL aggregations over actual transactions: search-to-cart, checkout funnel, booking conversion, Tailor Studio retention, CAD export volume, vendor SLA, technician ratings, net revenue/refund ratios.

---

## 4. Indian Market Regulatory & Operational Defaults

- **Currency & Taxes:** Default `INR` stored in integer paise (`₹1.00 = 100 paise`). GST rate rules stored per HSN/category (`0%`, `5%`, `12%`, `18%`), split into CGST/SGST (intra-state) or IGST (inter-state).
- **Privacy & DPDP Act 2023:** Explicit versioned `consent_records` for phone, location, marketing, and body measurement storage; self-service data export and account erasure/anonymization preserving statutory financial/tax ledger records.
- **Address Validation:** Standardized 6-digit Indian PIN code validation (`^[1-9][0-9]{5}$`), state codes, landmark field, optional coordinates.

---

## 5. Feature Implementation Matrix (Foundation Baseline)

| Domain / Feature | Status | Notes |
|---|---|---|
| Architecture & Domain Documentation (15 docs) | **Implemented** | Stage 2 complete |
| PostgreSQL Schema (`schema.sql`), Migrations & Seed | **Implemented** | Validated in PGlite (WASM PG) |
| Express 5 Core, Auth, RBAC, OpenAPI, Jobs | **Implemented** | Stage 4 foundation verified via Vitest + Supertest |
| Design System Tokens, Primitives & Motion | **Implemented** | Stage 5 foundation |
| 12 Representative Prototype Screens + Gallery | **Implemented** | Prototype UI backed by isolated dev fixture layer |
| Module A: Auth & Profile (Live Integration) | **Designed** | Prototype UI + Supabase Auth client wired; full live E2E requires Supabase keys |
| Module B: Marketplace Catalog & Checkout | **Planned** | Schema + API contracts designed; vertical slices 2–3 |
| Module C: On-Demand Sewing Machine Services | **Planned** | Schema + state machine designed; vertical slice 4 |
| Module D: TailorPath Studio ERP | **Planned** | Schema + prototype dashboard/orders built; vertical slice 5 |
| Module E: Cutting CAD Engine | **Implemented for evaluation** | Shared millimeter engine, reference panels, immutable projects, marker planning and vector evaluation exports. Garment cutting requires drafting and fit evidence. |
| Modules F–O (Videos, Local, Academy, Partner, B2B, Finance, Admin, Analytics) | **Designed** | Database tables, RLS, API contracts, and roadmap complete; vertical slices 7–13 |
