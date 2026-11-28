# TailorPath Security Architecture

## 1. Security Foundation & Threat Model

TailorPath handles sensitive personal measurements, residential addresses, masked phone contacts, KYC verification documents, business financial ledgers, and payment webhooks. Security controls are enforced server-side and at the PostgreSQL layer — **never solely on the client UI**.

---

## 2. Authentication & Session Verification

- **Authority:** Supabase Auth (`Google Sign-In` via ID token exchange, `Sign in with Apple`, and future compliant auth providers). No independent password hashing or custom JWT issuance system exists in Express.
- **Mobile Token Persistence:** Access and refresh tokens are stored in hardware-backed `expo-secure-store` on iOS/Android (never unencrypted `AsyncStorage`). On Web (Admin portal), session storage obeys strict origin/CORS boundaries and short-lived access tokens.
- **Express JWT Verification (`backend/src/middleware/authenticate.ts`):**
  1. Extracts `Bearer <token>` from `Authorization` header.
  2. Verifies cryptographic signature using Supabase JWKS (`jose.createRemoteJWKSet` for ES256/RS256) or explicitly configured Supabase JWT secret (`HS256`) with strict algorithm pinning.
  3. Validates `iss` (Supabase Auth issuer URL), `aud` (`authenticated`), and `exp` / `nbf`.
  4. Loads active user profile, suspended/deleted check, global roles, and organization memberships from PostgreSQL (`profiles`, `user_roles`, `organization_members`).

---

## 3. Authorization, RBAC & Multi-Tenant Isolation

Three concentric layers guard every protected endpoint:
1. **Authentication:** Verified Supabase `sub` mapped to an active, non-deleted `profiles` row.
2. **RBAC + Permission Check:** `requirePermission('studio.orders.write')` checks `role_permissions` across the user's assigned `roles`.
3. **Workspace / Resource Ownership Policy (`policies.ts`):**
   - Organization-scoped resources (`tailoring_orders`, `tailor_customers`, `customer_measurements`, `vendor_offers`, `institutional_requests`) validate `X-Organization-Id` or resource `organization_id` against `organization_members` (`status = 'active'`).
   - Personal resources (`orders`, `service_bookings`, `addresses`, `carts`) enforce `resource.user_id === req.auth.userId` unless the caller holds a verified `admin`/`support_agent` role with audit logging.
   - **Self-elevation lock:** `user_roles` mutations and `verification_requests` approvals are restricted strictly to privileged administrative endpoints; normal profile endpoints reject role arrays.

---

## 4. Database Security & RLS Architecture

- **Supabase Data API Hardening:** Mobile/web clients cannot bypass Express business logic (pricing, stock reservation, payment state, partner approval) via Supabase's PostgREST Data API:
  - `REVOKE INSERT, UPDATE, DELETE` from `anon` and `authenticated` roles on transactional tables (`orders`, `vendor_orders`, `order_items`, `payments`, `payment_attempts`, `refunds`, `financial_ledger_entries`, `settlements`, `inventories`, `inventory_reservations`, `service_bookings`, `service_quotes`, `user_roles`, `audit_logs`, `commission_rules`).
  - `ENABLE ROW LEVEL SECURITY` on **all** application tables.
  - Explicit read-only RLS policies only for tables explicitly consumed via Supabase Realtime or public read (e.g., user's own `notifications`, active `orders`/`service_bookings` status projections, `messages` for conversation participants).
- **Direct PostgreSQL Pool Role:** Express connects with a dedicated `tailorpath_api` database role (never unbounded superuser where avoidable), executes domain logic inside explicit transactions, and sets transaction-local context (`SET LOCAL app.current_user_id = ...`) when invoking RLS-aware queries.
- **`SECURITY DEFINER` Guardrails:** Any privileged SQL helper (`reserve_inventory_stock`, `app_is_org_member`) specifies `SECURITY DEFINER SET search_path = pg_catalog, public`, validates inputs and caller identity internally, and has `REVOKE ALL ... FROM PUBLIC` with explicit `EXECUTE` grants only to `tailorpath_api` (or `authenticated` where intentionally safe).

---

## 5. Financial & Webhook Security

- **Zero Client Price Trust:** Checkout, service quotes, and tailoring invoices recompute every unit price, tier discount, coupon, shipping charge, and GST split on the server from database records.
- **Raw Body Webhook Verification:** Payment webhook routes (`/api/v1/webhooks/razorpay`) capture raw `Buffer` bytes (`express.raw`) and verify `X-Razorpay-Signature` via timing-safe HMAC-SHA256 (`crypto.timingSafeEqual`) before parsing JSON or mutating state.
- **Replay & Duplicate Prevention:** Webhook event IDs are persisted into `payment_webhook_events` (`UNIQUE (provider, provider_event_id)`). Duplicate deliveries return `200 OK` idempotently without re-running side effects.
- **No Raw Card Storage:** Card PAN, CVV, and UPI PINs never touch TailorPath servers or logs.

---

## 6. Storage, Upload & Malware Controls

- **Public vs Private Separation:** Public catalog/store/avatar buckets are segregated from `private-customer-attachments`, `repair-attachments`, `cad-exports`, `invoices`, `verification-documents`, `course-assets`, and `purchased-patterns`.
- **Signed Upload & Download Flow:**
  1. Client requests upload ticket from Express (`POST /media/upload-url`), declaring purpose, MIME type, and byte size.
  2. Express checks authorization, validates allowed MIME/size limits, creates a pending media record with a UUID object key, and returns a short-lived signed upload URL.
  3. Client uploads directly to Supabase Storage (avoiding Express memory pressure).
  4. Completion webhook/confirm endpoint verifies magic bytes/MIME, enqueues async thumbnail/transcode/antivirus scan worker (`ClamAV` or cloud scanner adapter), and transitions media to `ready` before exposure.

---

## 7. Operational Hardening & Privacy (Indian DPDP Act 2023)

- **HTTP Hardening:** `helmet()` security headers, strict `CORS` allowlist (never `*` with credentials), strict `1mb` JSON limit (except designated routes), request timeouts (`30s`).
- **Rate Limiting:** Tiered IP + User rate limiters on auth, search, checkout, OTP/booking creation, and webhook endpoints.
- **Log Redaction:** Pino logger redacts `req.headers.authorization`, `req.headers.cookie`, `*.token`, `*.password`, `*.secret`, `*.phone`, `*.pan`, `*.aadhaar`, `*.bankAccount`.
- **Audit Trail:** Every admin, finance, role, KYC approval, price override, refund, and dispute decision writes an immutable `audit_logs` record (`actor_id`, `action`, `entity_type`, `entity_id`, `before_state`, `after_state`, `request_id`, `ip_address`).
- **PII Minimization:** Customer phone numbers are masked in technician/vendor views (proxied call/in-app masked chat); technician GPS coordinates are ephemeral to active `en_route` bookings and purged/truncated post-completion.
- **Data Subject Rights:** Explicit consent versioning (`consent_records`), downloadable JSON/PDF personal data export, and scheduled account erasure/anonymization.

## Phase 02 operational gates

Identity authorization and document policies are detailed in [AUTHORIZATION.md](AUTHORIZATION.md). The identity-export workflow provides the applicant's profile, saved addresses, preference records, consent history and application data. It does not impersonate a domain-wide statutory export. The app stores an explicit processing status and an expiring, user-scoped export.

Deletion requests enter operator review. An eligible anonymization removes application profile fields, address rows, device tokens and preferences, and disables the profile and its memberships. The operator must resolve organization ownership, stored media, and commerce/service/finance/dispute records first. The request then moves to `retention_review`. After confirming legal retention decisions, an authorized operator queues the worker to call Supabase's supported soft deletion. The worker confirms Auth erasure in PostgreSQL before completing the request. Soft deletion retains a database identity for foreign keys and required audit records. Hard deletion and statutory exports spanning other domains require a separately approved procedure. [Supabase Admin soft deletion](https://supabase.com/docs/reference/javascript/auth-admin-deleteuser).
