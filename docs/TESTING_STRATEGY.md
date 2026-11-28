# TailorPath Testing Strategy

## 1. Philosophy & Integrity Rules

Tests verify real behavior with deterministic fixtures and isolated sandboxes. We **never** mock success on production endpoints, skip failing assertions, or mark untested modules as verified.

---

## 2. Backend Verification Layers (`backend/tests/`)

| Layer | Runner & Libraries | Scope |
|---|---|---|
| **Unit Tests** | Vitest | CAD parametric pattern math (reference garment maker test vectors), financial minor-unit arithmetic/GST splits, state machine guards, env validation |
| **Database Schema & RLS Tests** | Vitest + `@electric-sql/pglite` | Executes actual PostgreSQL DDL (`schema.sql`), `seed.sql`, `CHECK`/`UNIQUE` constraints, triggers (`prevent_immutable_mutation`), atomic stock reservation concurrency, and RLS policies |
| **API Contract & Middleware Tests** | Vitest + Supertest | Express 5 `/health`, `/ready`, `/version`, `/openapi.json`, error serialization, correlation IDs, JWT verification (valid/expired/tampered), RBAC/403 checks, rate limits |
| **Concurrency & Idempotency Tests** | Vitest + PostgreSQL | Simultaneous stock reservation tests (no overselling), double-booking exclusion constraint tests, payment webhook deduplication, idempotent checkout replay |
| **Security Policy Tests** | Vitest | Ensures `anon`/`authenticated` DB roles cannot mutate protected tables directly, verifies `SECURITY DEFINER` search paths, verifies log secret redaction |

---

## 3. Frontend Verification Layers (`frontend/tests/`)

| Layer | Runner & Libraries | Scope |
|---|---|---|
| **Pure Logic & Store Tests** | Jest / Vitest (`jest-expo` or `vitest`) | Currency formatting (INR paise), localization key completeness across `en`/`kn`/`te`/`hi`, Zustand cart/workspace stores, CAD preview math parity |
| **Component & Accessibility Tests** | `@testing-library/react-native` | Design system primitives (`AppButton`, `AppInput`, `ProductCard`, `MetricTile`, `EmptyState`, `ErrorState`), disabled/loading/error states, accessibility labels |
| **Form Validation Tests** | React Hook Form + Zod | Address PIN validation, customer measurement bounds, service booking schema |
| **Visual & Responsive Inspection** | Chrome / Expo Web + Emulator | Inspects the 12 prototype screens + Component Gallery across small Android (`360x740`), standard (`390x844`), large (`430x932`), tablet/web (`1280x800`), dark mode, and long localized strings |

---

## 4. End-to-End Mobile Tests (Post-Slice Integration)

Planned **Maestro** test flows (`frontend/.maestro/` when Maestro + target emulator/simulator + staging Supabase are wired):
1. Guest catalog browse -> product detail -> add to cart -> auth gate prompt.
2. Google Sign-In (test credential) -> profile completion -> PIN check -> checkout (Razorpay test mode) -> order tracking.
3. Service category -> brand/issue -> slot selection -> booking confirmation -> quote approval.
4. Tailor workspace switch -> add customer -> record blouse measurements -> create tailoring order -> open CAD workspace & export preview.
5. Vendor product publish -> Admin approval -> public catalog visibility.
