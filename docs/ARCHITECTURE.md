# TailorPath System Architecture

> **Stage:** 1–2 Foundation Architecture  
> **Architecture Pattern:** Domain-Driven Modular Monolith  
> **Runtime:** Node.js LTS + Express 5 (API & Workers) · Supabase (PostgreSQL, Auth, Storage, Realtime) · React Native / Expo SDK 58 (iOS, Android, Admin Web)

---

## 1. Stage 1 — Repository & Dependency Audit Report

### 1.1 Existing Repository State
- **Target directory:** `/Users/bhanureddy/Desktop/TailorPath`
- **Audit finding:** The directory was completely empty prior to initialization (`total 0`, no existing `package.json`, source files, or lockfiles).
- **Files preserved:** None applicable (greenfield repository).
- **Files introduced:** Strict two-directory root structure containing `frontend/` and `backend/` only.

### 1.2 Toolchain & Environment Verification
| Tool / Runtime | Status on Build Host | Version / Notes |
|---|---|---|
| Node.js | Available | `v24.18.0` |
| pnpm / npm | Available | `pnpm 11.21.0`, `npm 11.16.0` |
| Java (OpenJDK) | Available | `21.0.10` |
| Android Studio & SDK | Available | `adb` present; AVDs `Pixel_9a`, `Pixel_Tablet` |
| EAS CLI | Available | Installed globally |
| Watchman | Available | Homebrew |
| Google Chrome | Available | Installed in `/Applications` |
| Docker | Not installed | Container build verified via Dockerfile lint/review only unless installed |
| PostgreSQL (`psql`) / Supabase CLI | Not installed | SQL validated locally via `@electric-sql/pglite` (WASM PostgreSQL); full Supabase Auth/Storage/PostGIS requires target Supabase project |
| Xcode (full IDE) | Not installed | Only Command Line Tools present; iOS native builds require EAS Build or macOS Xcode |
| Maestro CLI | Not installed | Mobile E2E flows scripted in architecture; execution deferred until Maestro + simulator/emulator target is booted |

### 1.3 Selected Dependency Matrix & Compatibility Assessment
| Layer | Package | Selected Version Strategy | Compatibility & Risk Notes |
|---|---|---|---|
| **Frontend Core** | `expo` / `react-native` / `react` | Expo SDK `58.1.0` / RN `0.88.1` / React `19.3.0` | New Architecture & Hermes enabled. React 19 requires compatible testing utilities (`@testing-library/react-native >= 14`). |
| **Navigation** | `expo-router` | `~58.0.33` | File-based routing supporting mobile + responsive web admin routes. |
| **Animations & Gestures** | `react-native-reanimated` + `react-native-gesture-handler` + `react-native-worklets` | `4.7.1` / `~3.3.0` / `0.13.0` | **Verified compatibility:** RNGH `3.3.0` re-exports `BaseGesture` / `GestureDetector` bridge (`LegacyGestureDetector`), maintaining compatibility with `@gorhom/bottom-sheet@5.2.14`. |
| **Bottom Sheet** | `@gorhom/bottom-sheet` | `^5.2.14` | Peer dependency `react-native-reanimated >= 4.0.0-`, `react-native-gesture-handler >= 2.16.1`. Requires `GestureHandlerRootView` at root. |
| **Lists & Media** | `@shopify/flash-list`, `expo-image`, `expo-video` | `~2.3.2`, `~58.0.19`, `~58.0.14` | FlashList v2 removes manual `estimatedItemSize` necessity while supporting recycling; Expo Video replaces deprecated `expo-av`. |
| **CAD Canvas** | `@shopify/react-native-skia` | `2.14.0` | Requires React `>=19`, RN `>=0.78`, Reanimated `>=4.0`, Worklets `>=0.7`. Web rendering requires CanvasKit loader (`WithSkiaWeb`) or graceful SVG/Canvas2D fallback during SSR/web static export. |
| **Auth** | `@supabase/supabase-js` + `@react-native-google-signin/google-signin` + `expo-apple-authentication` | `^2.119.2`, `^17.0.0`, `~58.0.3` | Google Sign-In requires Expo dev build (custom native module, not Expo Go). |
| **Forms & Validation** | `react-hook-form` + `@hookform/resolvers` + `zod` | `^7.x`, `^7.0.9`, `^4.6.7` | `@hookform/resolvers@7` aligns with `zod ^4.0.0`. |
| **Backend Core** | `express` + `zod` + `@asteasolutions/zod-to-openapi` | `^5.3.0`, `^4.6.7`, `^9.1.0` | Express 5 natively forwards async errors to error middleware; `zod-to-openapi@9.1.0` supports `zod ^4.0.0`. |
| **Database & Tests** | `pg`, `@supabase/supabase-js`, `vitest`, `supertest`, `@electric-sql/pglite` | `^8.23.1`, `^2.119.2`, `latest`, `latest`, `^0.4.x` | PGlite provides authentic PostgreSQL query/constraint/PLpgSQL execution in Vitest without needing a local Docker daemon. |

### 1.4 Technical Risks Identified
1. **Skia Web / SSR Bundling:** `@shopify/react-native-skia` relies on `canvaskit-wasm` on web and native JSI bindings on iOS/Android. Mitigation: isolate CAD rendering behind platform-aware `CADCanvas` wrapper (`CADCanvas.native.tsx` / `CADCanvas.web.tsx` or `WithSkiaWeb` lazy load) while keeping the parametric math engine 100% pure TypeScript.
2. **Expo Go vs Development Builds:** Native Google Sign-In, Skia, Reanimated 4, and Notifications require `expo-dev-client` development builds. Mitigation: configure `eas.json` profiles (`development`, `staging`, `production`) and keep dev-only fixtures runnable on web/dev-client without native Google credentials when testing UI.
3. **Supabase Data API Bypass:** Direct client access to Supabase PostgreSQL via PostgREST could bypass Express business logic if grants/RLS are overly permissive. Mitigation: lock down tables with strict RLS and `REVOKE` direct mutations on transactional tables (`orders`, `payments`, `inventories`, `settlements`), routing mutations exclusively through Express.
4. **Express 5 Raw Body for Webhooks:** Payment webhooks (Razorpay) require raw unparsed request body bytes for HMAC-SHA256 verification. Mitigation: register raw-body capture specifically on `/api/v1/webhooks/*` before global JSON body parsing.

---

## 2. Architectural Style & System Boundaries

TailorPath is built as a **Domain-Driven Modular Monolith** inside `backend/`, paired with a single multi-platform Expo application (`frontend/`) targeting Android, iOS, and Web (Administration & Partner portals).

```
+-----------------------------------------------------------------------+
|                       TAILORPATH CLIENT (frontend/)                   |
|  Expo SDK 58 · Expo Router · TanStack Query · Zustand · Skia · SQLite |
+---------------------+-------------------------+-----------------------+
                      | HTTPS + Bearer JWT      | Auth / Direct Signed Upload
                      v                         v
+----------------------------------+   +--------------------------------+
|     EXPRESS 5 API (backend/)     |   |       SUPABASE PLATFORM        |
|  - JWT & RBAC Authorization      |   |  - Supabase Auth (Google/Apple)|
|  - Zod Validation & OpenAPI      |   |  - Supabase Storage (Signed)   |
|  - Domain Services & State Mach. |   |  - Supabase Realtime (WS)      |
|  - Financial & CAD Engines       |   +---------------+----------------+
+--------+----------------+--------+                   |
         |                |                            |
         | pg Pool        | Outbox / Jobs              |
         v                v                            v
+-----------------------------------------------------------------------+
|                     SUPABASE POSTGRESQL DATABASE                      |
|  Domain Schemas · Row Level Security · Triggers · Ledger · Job Queue  |
+-----------------------------------------------------------------------+
         ^
         | Poll / Lock (`FOR UPDATE SKIP LOCKED`)
+--------+--------------------------------------------------------------+
|                 BACKGROUND WORKER PROCESS (backend/)                  |
|  Notifications · Invoices · CAD Exports · Media Jobs · Reconciliation |
+-----------------------------------------------------------------------+
         |
         | Replaceable Adapter Interfaces
         v
+-----------------------------------------------------------------------+
|  EXTERNAL ADAPTERS: Razorpay · Payouts · Shiprocket/Delhivery · Maps  |
|  FCM/APNs · SES/Resend · WhatsApp Business · Cloudflare/Mux · Billing |
+-----------------------------------------------------------------------+
```

### 2.1 Why a Modular Monolith?
- **Transactional Integrity:** E-commerce checkout (cart validation -> stock lock -> order split -> ledger entry) and service quote approvals require ACID PostgreSQL transactions across multiple domains.
- **Zero Distributed Overhead:** No Kafka, Redis, Elasticsearch, or service mesh until measured load dictates extraction. PostgreSQL `FOR UPDATE SKIP LOCKED` powers durable background jobs, and PostgreSQL FTS + `pg_trgm` powers initial catalog/store search.
- **Clear Extraction Seams:** Each module in `backend/src/modules/<domain>/` exposes a strict `service.ts` public interface and emits domain events via the transactional outbox (`outbox_events`).

---

## 3. Standard 11-Step Request Lifecycle

1. **Client Initiation:** Mobile/Web client builds request via typed OpenAPI client (`frontend/src/services/api/`).
2. **Token Attachment:** Client attaches current Supabase access token (`Authorization: Bearer <jwt>`) and `X-Request-Id` / `Idempotency-Key` (for mutations).
3. **Authentication Middleware:** Express verifies the Supabase JWT signature (JWKS/ES256 or configured HS256 secret), checks `iss`, `aud`, and `exp`, and hydrates `req.auth`.
4. **Authorization Middleware:** Policy layer evaluates RBAC permissions, active workspace/organization membership, and resource ownership before domain execution.
5. **Payload Validation:** `validateRequest(zodSchema)` validates `body`, `query`, and `params`, rejecting invalid input with structured `422` field errors.
6. **Domain Execution:** Thin controller delegates to `service.ts`, which executes state machine transitions, pricing, and domain rules.
7. **Transactional Persistence:** Repository executes parameterized SQL via `pg` within `withTransaction()` where multi-table atomicity or row locks (`SELECT ... FOR UPDATE`) are required.
8. **Database Enforcement:** PostgreSQL `CHECK`, `UNIQUE`, `FOREIGN KEY`, triggers, and immutability guards provide the final integrity boundary.
9. **Domain Outbox Events:** Within the same DB transaction, domain events are appended to `outbox_events` and audit entries to `audit_logs`.
10. **Standardized Response:** Controller returns `{ data, meta, requestId }` (or normalized error `{ error: { code, message, details, requestId } }`).
11. **Cache Synchronization:** TanStack Query invalidates or selectively updates affected query keys; background workers consume `outbox_events` asynchronously for push, WhatsApp, email, and export jobs.

---

## 4. Backend Module Inventory & Ownership

| Module | Directory (`backend/src/modules/`) | Owned Tables / Concepts |
|---|---|---|
| `health` | `modules/health/` | `/health`, `/ready`, `/version` diagnostics |
| `auth` | `modules/auth/` | Session introspection, workspace switching, account deletion requests |
| `identity` | `modules/identity/` | `profiles`, `roles`, `permissions`, `user_roles`, `organizations`, `organization_members`, `addresses`, `consent_records`, `device_tokens` |
| `catalog` | `modules/catalog/` | `categories`, `brands`, `products`, `product_variants`, `product_attributes`, `vendor_offers`, `price_tiers`, `inventories` |
| `cart` | `modules/cart/` | `wishlists`, `carts`, `cart_items`, `coupons` |
| `orders` | `modules/orders/` | `orders`, `vendor_orders`, `order_items`, `shipments`, `return_requests` |
| `services` | `modules/services/` | `service_categories`, `services`, `service_price_rules`, `technicians`, `service_bookings`, `inspection_reports`, `service_quotes`, `service_warranties` |
| `studio` | `modules/studio/` | `tailor_businesses`, `tailor_customers`, `measurement_templates`, `customer_measurements`, `tailoring_orders`, `tailor_staff`, `tailor_inventory`, `business_expenses`, `invoices`, `appointments` |
| `cad` | `modules/cad/` | `pattern_templates`, `pattern_template_versions`, `cad_projects`, `cad_project_versions`, `cad_exports`, `cad_validation_cases` |
| `content` | `modules/content/` | `creator_profiles`, `videos`, `video_comments`, `courses`, `course_lessons`, `marketplace_patterns`, `content_entitlements`, `content_reports` |
| `local` | `modules/local/` | `local_stores`, `store_operating_hours`, `tailor_portfolios`, `tailoring_requests` |
| `institutional` | `modules/institutional/` | `institutional_requests`, `institutional_quotes`, `institutional_quote_items` |
| `finance` | `modules/finance/` | `payments`, `payment_attempts`, `refunds`, `financial_ledger_entries`, `commission_rules`, `settlements`, `subscriptions`, `payment_webhook_events` |
| `communications` | `modules/communications/` | `notifications`, `conversations`, `messages`, `support_tickets`, `disputes` |
| `partners` | `modules/partners/` | `verification_requests`, partner onboarding & dashboards (`vendors`, `technicians`) |
| `admin` | `modules/admin/` | `feature_flags`, `banners`, `application_settings`, `audit_logs`, moderation, reconciliation |
| `analytics` | `modules/analytics/` | `activity_events`, `analytics_events`, verified operational aggregations |

Cross-module communication rules:
- Modules **never** query another module's private tables via raw SQL joins for mutations.
- Read-only cross-domain lookups (e.g., checkout verifying address serviceability) invoke the owning module's `service.ts` interface or read-optimized PostgreSQL views.
- Asynchronous side effects flow through `outbox_events` and `background_jobs`.

---

## 5. External Integration Adapter Architecture

All third-party integrations live behind TypeScript interfaces in `backend/src/integrations/`:

| Capability | Interface (`integrations/contracts.ts`) | Primary Implementation | Replaceable Alternatives |
|---|---|---|---|
| Payment Gateway | `PaymentGatewayAdapter` | `RazorpayAdapter` | Cashfree, PayU, Stripe India |
| Vendor Settlements | `PayoutAdapter` | `RazorpayRouteAdapter` | Cashfree Payouts, Bank IMPS/NEFT batch |
| Shipping & Logistics | `LogisticsAdapter` | `ShiprocketAdapter` | Delhivery, BlueDart, Pickrr |
| Geocoding & Maps | `GeocodingAdapter` | `GoogleMapsAdapter` / `MapMyIndiaAdapter` | Nominatim/OSRM fallback |
| Push Notifications | `PushNotificationAdapter` | `ExpoPushAdapter` + `FCMAdapter` | Direct APNs/FCM |
| Email Delivery | `EmailAdapter` | `ResendAdapter` / `SESAdapter` | Postmark, SendGrid |
| WhatsApp Business | `WhatsAppAdapter` | `MetaCloudWhatsAppAdapter` | Gupshup, Interakt |
| Video Transcoding | `MediaProcessingAdapter` | `MuxAdapter` / `CloudflareStreamAdapter` | AWS MediaConvert |
| Digital Store Billing | `StoreBillingAdapter` | `AppStorePlayBillingVerifier` | RevenueCat (receipt verification) |

Every adapter ships with a strict **Sandbox / Mock Dev Adapter** gated behind `NODE_ENV !== 'production'` and explicit feature config — production builds fail startup validation if live credentials are missing.
