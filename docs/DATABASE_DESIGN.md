# TailorPath PostgreSQL Database Design

## 1. Overview & Principles

- **Engine:** PostgreSQL 15+ (Supabase managed PostgreSQL).
- **Identifiers:** UUID v4 (`gen_random_uuid()`) for primary keys; human-readable business codes (`TP-ORD-YYYYMM-XXXXXX`, `TP-SRV-...`, `TP-TLR-...`, `TP-INV-...`) generated atomically via PostgreSQL sequences/functions.
- **Timezones:** All timestamps are `timestamptz` stored in UTC (`now()`).
- **Money:** All monetary fields use `bigint` integer minor units (e.g., paise for INR, `1 INR = 100 paise`) paired with `currency char(3) NOT NULL DEFAULT 'INR'`. Zero `FLOAT` / `REAL` / `DOUBLE PRECISION` columns for financial values.
- **Drift Prevention:** Ordered SQL migrations live in `backend/supabase/migrations/0001_*.sql`. Running `backend/scripts/build-schema.mjs` deterministically concatenates migrations with header guards into `backend/schema.sql`, ensuring `schema.sql` and migrations never drift.

---

## 2. Logical Entity Consolidation & Normalization Decisions

To satisfy every logical entity listed in Section 8 of the specification cleanly without over-fragmenting transactional paths:

1. **Identity & RBAC (`0001_extensions_and_identity.sql`)**
   - `profiles`, `roles`, `permissions`, `role_permissions`, `user_roles`, `organizations`, `organization_members`, `organization_invitations`, `addresses`, `user_preferences`, `consent_records`, `device_tokens`, `verification_requests`.
   - `user_roles` supports optional `organization_id` (`NULL` for global roles like `customer`/`admin`, non-null for org-scoped roles like `tailor_staff`/`vendor_staff`).
   - Enforces `profiles.last_active_workspace_id` FK and single active default address per user (`idx_addresses_single_default_user`).
2. **Marketplace (`0002_marketplace.sql`)**
   - `categories`, `brands`, `products`, `product_variants`, `product_attributes`, `product_attribute_values`, `product_media`, `vendors`, `vendor_offers`, `price_tiers`, `inventories`, `inventory_movements`, `inventory_reservations`, `wishlists`, `wishlist_items`, `carts`, `cart_items`, `coupons`, `coupon_redemptions`, `promotions`, `orders`, `vendor_orders`, `order_items`, `order_status_history`, `shipments`, `shipment_events`, `return_requests`, `return_items`, `product_reviews`.
   - **Separation:** `products` (shared catalog) -> `product_variants` (physical SKU) -> `vendor_offers` (seller price/MOQ/SLA) -> `inventories` (on-hand + reserved stock with `CHECK (reserved_qty >= 0 AND reserved_qty <= available_qty)`).
3. **Services (`0003_services.sql`)**
   - `service_categories`, `services`, `service_price_rules`, `technicians`, `technician_skills`, `technician_service_areas`, `technician_availability`, `service_bookings`, `booking_assignments`, `booking_status_history`, `inspection_reports`, `service_quotes`, `service_quote_items`, `service_parts`, `service_reviews`, `service_warranties`.
   - **Double-booking prevention:** `booking_assignments` enforces a partial unique index `(technician_id, scheduled_slot_start) WHERE status IN ('assigned', 'accepted', 'scheduled', 'en_route', 'arrived', 'in_progress')`.
4. **Tailor ERP (`0004_tailor_erp.sql`)**
   - `tailor_businesses`, `tailor_customers`, `measurement_templates`, `customer_measurements`, `measurement_versions`, `garment_types`, `tailoring_orders`, `tailoring_order_items`, `tailoring_order_status_history`, `tailoring_order_attachments`, `tailor_staff`, `staff_assignments`, `tailor_inventory`, `tailor_inventory_movements`, `business_expenses`, `invoices`, `invoice_items`, `appointments`.
   - Every table carries `tailor_business_id` for strict tenant isolation.
5. **CAD (`0005_cad.sql`)**
   - `pattern_templates`, `pattern_template_versions`, `pattern_parameters`, `cad_projects`, `cad_project_versions`, `cad_pattern_pieces`, `cad_exports`, `cad_validation_cases`.
   - `pattern_template_versions` stores `verification_status` (`experimental`, `verified`, `deprecated`) and immutable mathematical schema metadata.
6. **Content & Academy (`0006_content_academy.sql`)**
   - `creator_profiles`, `videos`, `video_media`, `video_likes`, `video_comments`, `video_saves`, `creator_follows`, `content_reports`, `tagged_products`, `courses`, `course_modules`, `course_lessons`, `course_enrollments`, `lesson_progress`, `marketplace_patterns`, `pattern_licenses`, `pattern_purchases`, `content_entitlements`.
7. **Local & Institutional Commerce (`0007_local_institutional.sql`)**
   - `local_stores`, `store_operating_hours`, `store_service_areas`, `tailor_portfolios`, `tailoring_requests`, `institutional_requests`, `institutional_quotes`, `institutional_quote_items`.
8. **Finance & Operations (`0008_finance_ops.sql`)**
   - `payments`, `payment_attempts`, `refunds`, `financial_ledger_entries`, `commission_rules`, `commissions`, `settlements`, `settlement_items`, `subscription_plans`, `subscriptions`, `payment_webhook_events`, `payment_reconciliation_records`.
   - `notifications`, `notification_preferences`, `conversations`, `conversation_participants`, `messages`, `support_tickets`, `ticket_messages`, `disputes`, `audit_logs`, `activity_events`, `analytics_events`, `feature_flags`, `banners`, `application_settings`, `idempotency_keys`, `outbox_events`, `background_jobs`.
9. **Security, Functions & Storage (`0009_security_rls_functions.sql`)**
   - Helper authorization functions (`app_current_user_id`, `app_has_role`, `app_is_org_member`), atomic SQL transaction functions (`reserve_inventory_stock`, `release_expired_inventory_reservations`), updated_at triggers, immutable ledger/audit triggers, baseline RLS enablement and policies across domain tables, and Supabase Storage bucket definitions & `storage.objects` policies.

---

## 3. Domain Ownership & ER Highlights

```
profiles 1--* addresses
profiles 1--* user_roles *--1 roles *--* permissions
profiles 1--* organization_members *--1 organizations
organizations 1--0..1 vendors | tailor_businesses | local_stores

products 1--* product_variants 1--* vendor_offers 1--1 inventories
orders 1--* vendor_orders 1--* order_items *--1 vendor_offers
orders 1--* payments 1--* financial_ledger_entries

service_bookings 1--* booking_assignments *--1 technicians
service_bookings 1--0..1 inspection_reports 1--* service_quotes 1--* service_quote_items

tailor_businesses 1--* tailor_customers 1--* customer_measurements 1--* measurement_versions
tailor_businesses 1--* tailoring_orders 1--* tailoring_order_items
cad_projects 1--* cad_project_versions 1--* cad_pattern_pieces
```

---

## 4. Concurrency, Integrity & Immutability

### 4.1 Stock Reservation & Checkout Atomicity
- `inventories` holds `available_qty >= 0` and `reserved_qty >= 0` with `CHECK (reserved_qty <= available_qty)`.
- `reserve_inventory_stock(p_offer_id, p_order_id, p_qty, p_ttl_minutes)` locks the `inventories` row using `SELECT ... FOR UPDATE`, verifies `available_qty - reserved_qty >= p_qty`, increments `reserved_qty`, and inserts a time-bounded row into `inventory_reservations` (`expires_at`).
- A background job sweeps expired reservations (`status = 'active' AND expires_at < now()`) and atomically decrements `reserved_qty`.

### 4.2 Immutable Financial & Audit Tables
- `financial_ledger_entries` and `audit_logs` attach a `BEFORE UPDATE OR DELETE` trigger (`prevent_immutable_mutation()`) that raises an exception (`42501` / `P0001`), preventing tampering even by application code. Corrections require compensating ledger entries.

### 4.3 Idempotency & Webhook Replay Protection
- `idempotency_keys` uses `UNIQUE (actor_id, scope, idempotency_key)` and stores `request_hash`, `response_status`, and `response_body`.
- `payment_webhook_events` uses `UNIQUE (provider, provider_event_id)` to guarantee at-most-once processing of Razorpay/payment webhooks.

---

## 5. Indexing & Query Pattern Strategy

Indexes are created intentionally around expected hot-path queries (never indiscriminately):

| Query Pattern | Index |
|---|---|
| Product catalog search (FTS + typo tolerance) | `GIN (search_vector)` + `GIN (title gin_trgm_ops)` on `products` |
| Cursor pagination of orders/bookings by user | `(user_id, created_at DESC, id DESC)` on `orders`, `service_bookings` |
| Active offers per variant sorted by effective price | `(variant_id, unit_price_minor ASC) WHERE status = 'active'` on `vendor_offers` |
| PIN code serviceability for technicians & stores | `(pin_code, is_active)` on `technician_service_areas`, `store_service_areas` |
| Tailor ERP daily dashboard (due deliveries/trials) | `(tailor_business_id, status, delivery_due_at)` on `tailoring_orders` |
| Background job worker polling | `(status, run_after ASC, priority DESC) WHERE status IN ('queued', 'retry')` on `background_jobs` |
| Outbox publisher polling | `(published_at) WHERE published_at IS NULL` on `outbox_events` |

Query plans (`EXPLAIN (ANALYZE, BUFFERS)`) are run during vertical slice integration tests against seeded volumes.

---

## 6. Storage Buckets & Access Separation

| Bucket | Public? | Max Size | Allowed MIME Types | Access Rule |
|---|---|---|---|---|
| `public-product-media` | Yes | 10 MB | `image/jpeg`, `image/png`, `image/webp` | Public read; approved vendor/admin write |
| `public-store-media` | Yes | 10 MB | `image/jpeg`, `image/png`, `image/webp` | Public read; org owner/admin write |
| `public-profile-media` | Yes | 5 MB | `image/jpeg`, `image/png`, `image/webp` | Public read; owning user write |
| `published-videos` | Yes (CDN) | 250 MB | `video/mp4`, `video/quicktime`, `application/x-mpegURL` | Public read when `published`; creator/worker write |
| `video-thumbnails` | Yes | 2 MB | `image/jpeg`, `image/webp` | Public read; worker/creator write |
| `private-customer-attachments` | **No** | 15 MB | `image/jpeg`, `image/png`, `image/webp`, `application/pdf` | Signed URLs; tailor org + owning customer only |
| `repair-attachments` | **No** | 25 MB | `image/*`, `video/mp4` | Signed URLs; booking customer + assigned tech + admin |
| `cad-exports` | **No** | 25 MB | `application/pdf`, `image/svg+xml`, `application/dxf` | Signed URLs; project owner/org only |
| `invoices` | **No** | 5 MB | `application/pdf` | Signed URLs; buyer + seller + admin |
| `verification-documents` | **No** | 10 MB | `image/jpeg`, `image/png`, `application/pdf` | Signed URLs; uploader + compliance admin only |
| `course-assets` | **No** | 250 MB | `video/mp4`, `application/pdf`, `image/*` | Signed URLs; verified `content_entitlements` holder |
| `purchased-patterns` | **No** | 25 MB | `application/pdf`, `image/svg+xml`, `application/zip` | Signed URLs; verified `content_entitlements` holder |

---

## 7. Data Retention & Soft Deletion Policy

- **Financial, order, tax invoice, and audit records:** Retained immutably for **8 years** per Indian GST/Income Tax statutory compliance; anonymized upon user account deletion rather than hard-deleted.
- **Measurement records, custom design attachments, and CAD projects:** Deleted or unlinked from PII within **30 days** of verified account erasure request unless tied to an open tailoring order.
- **Idempotency keys & expired sessions:** Purged via scheduled background cleanup job after **7–30 days**.
- **Soft deletion (`deleted_at`):** Used only on user-recoverable catalog/business entities (`products`, `tailor_customers`, `cad_projects`, `videos`); never used to mask ledger/audit history.

## Phase 03 marketplace migration map

- `0012_marketplace_catalog.sql` extends products, variants, categories, offers and inventory. It adds inherited attribute assignments, normalized variant values, exact units, seller SKUs, stock locations, discovery entities and marketplace RLS.
- `0013_marketplace_operations.sql` adds seller provisioning, revision history, moderation decisions, offer validation and stock mutation functions.
- `0014_marketplace_discovery.sql` adds public projections, authoritative quotes, verified purchase ratings and indexed search.
- `0015_marketplace_workspaces.sql` adds admin mutations, private media workflow, saved-product writes and transactional CSV jobs.
- `0016_marketplace_operational_controls.sql` adds dry-run imports, stock alerts and sync indexing, store links, vendor collections, account erasure cleanup and analytics retention.

Public reads run through API projections. New marketplace tables enable RLS and revoke Data API access by default. The previous limited, read-only catalog RLS projection remains for compatibility. Regenerate `backend/schema.sql` with `pnpm db:build-schema`.

Use the development-only [marketplace fixture](../supabase/fixtures/marketplace.sql) in a disposable database with `SET app.allow_marketplace_fixtures='on'` in the same session. The fixtures contain two seller offers on one machine, fabric in fractional units, a wholesale-only spool offer, a suspended offer, an out-of-stock variant and a seller proposal.

## Phase 04 commerce migrations

- 0017 and 0018 introduce authoritative cart and checkout snapshots, delivery tariffs, promotions and exact SKU reservations.
- 0019 and 0020 add the durable provider inbox, unique captures, immutable posting groups, fulfillment, returns, refunds, verified reviews and order support.
- 0021 and 0022 add reconciliation scheduling, COD remittance evidence, frozen commission policies and independently approved settlement records.
- 0023 and 0024 add immutable issued commerce documents, replacement shipments and signed refund event application.

## Phase 09 video domain

Migrations 0055 to 0057 extend the existing creator and video records. They isolate upload sessions, state history, provider events, public eligibility, interactions, watch sessions, moderation reports, video commerce references and referral attribution. [Video platform architecture](VIDEO_PLATFORM_ARCHITECTURE.md)
