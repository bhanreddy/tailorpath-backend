# TailorPath Subsequent Implementation Roadmap

Following approval of the **Stage 1–7 Architecture & Design Foundation**, full-product execution proceeds strictly in end-to-end vertical slices. Every slice delivers PostgreSQL migrations/queries, Express APIs, RBAC policies, frontend integration, error/offline states, and automated tests before moving forward.

---

## Vertical Slice Sequence

| Slice | Domain | Core Deliverables | Key Dependencies |
|---|---|---|---|
| **Slice 1** | Authentication & Profile Management | Supabase Google/Apple auth exchange, profile completion, DPDP consents, addresses, workspace switcher, account deletion | Foundation + Supabase Project |
| **Slice 2** | Marketplace Catalog & Vendor Onboarding | Vendor KYC submission, admin approval, categories/attributes, multi-vendor SKUs/offers, FTS+trigram search, wishlist | Slice 1 + Storage buckets |
| **Slice 3** | Cart, Checkout, Payment & Fulfillment | Server-side cart, coupon/GST engine, stock reservation, Razorpay intent + webhook, vendor split orders, invoices, returns | Slice 2 + Razorpay |
| **Slice 4** | Technician Onboarding & Service Bookings | Tech KYC/coverage/availability, configurable visit fee, booking state machine, arrival OTP, inspection & repair quote approval, warranties | Slice 1 + Razorpay + Maps |
| **Slice 5** | Tailor ERP (TailorPath Studio) | Tailor business workspace, customer CRM, garment measurement templates/versions, order pipeline, staff workload, material stock, expenses, invoices, WhatsApp share | Slice 1 + PDF/WhatsApp adapters |
| **Slice 6** | Cutting CAD & Pattern Engine | Versioned template registry, Blouse/Kurti/Salwar/Shirt/Trouser/Sleeve/Neckline parametric engines, Skia canvas gestures/undo, fabric optimizer, worker A4 tiled PDF/SVG exports | Slice 5 + Worker queue |
| **Slice 7** | Local Stores & Tailor Discovery | City/PIN store & tailor directory, store inventory, click-and-collect, custom tailoring requests -> Tailor Studio ERP handoff | Slices 2, 5 + Geocoding |
| **Slice 8** | Short Videos & Creator Ecosystem | Signed video upload, background transcoding/thumbnails, FlashList vertical feed, likes/saves/comments/follows, product & CAD tagging, moderation | Slice 2 + Video pipeline |
| **Slice 9** | Academy & Pattern Marketplace | Courses/lessons, downloadable pattern licensing, Apple IAP / Google Play Billing receipt verification, `content_entitlements`, creator payouts | Slices 6, 8 + Store Billing |
| **Slice 10** | Institutional B2B Orders | Isolated B2B uniform RFQ, size breakdown, partner bidding, negotiation history, milestone invoicing | Slices 2, 5 |
| **Slice 11** | Advanced Partner Management | Bulk CSV SKU import, promotions engine, shipping labels, detailed settlement schedules & payout reconciliation | Slices 3, 4 |
| **Slice 12** | Administration & Analytics | Full `/admin` Expo Web portal (KYC, moderation, pricing, flags, banners, disputes, refunds, settlements, audit logs) + event analytics dashboards | All slices |
| **Slice 13** | Production Hardening & Release | Release-build Android 60fps profiling, query plan tuning, security penetration audit, Maestro E2E suite, Play Store & App Store submission | All slices |

---

## Unresolved Product & Business Decisions (To Confirm Before Live Slices)

1. **Commission & Fee Schedule:** Exact platform commission percentage per marketplace category (`sewing_machines`, `fabrics`, `trims`) and technician spare-part markup rules.
2. **COD Serviceability Policy:** Maximum COD order threshold (e.g., ₹10,000), eligible PIN zones, and COD convenience fee rules.
3. **Academy & Pattern Monetization Split:** Exact Apple/Google IAP tier mapping for paid courses and licensed patterns vs web checkout eligibility.
4. **Return Window & Tailoring Cancellation Policy:** Category-specific return days (e.g., 7 days machinery vs non-returnable cut fabrics) and tailor advance forfeiture thresholds.
5. **Preferred Live Providers:** Confirmation of Razorpay Route vs Cashfree, Shiprocket vs Delhivery, Mux vs Cloudflare Stream, and Meta WhatsApp BSP credentials.
