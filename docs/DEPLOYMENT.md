# TailorPath Deployment, Environments & Operations Guide

## TailorPath staging setup

The Supabase staging project `myhqbmqgfitlofzbwmzh` is in Mumbai. Firebase and Google Cloud share the `tailorpath-staging-b07f9` project. Google OAuth has web, Android debug and iOS clients. Its publishing status is Testing, with `tailorpathhub@gmail.com` listed as a test user. Supabase uses `http://localhost:8081/auth-callback` for the local web app and `tailorpath://auth-callback` for the native app.

The hosted project records migrations `0001` through `0011` and has the staging reference seed. The API and background worker use separate scoped logins on the Supabase session pooler with TLS certificate verification. Managed Storage already enables row security. Migration `0009` enables it only when the table exists and row security is off so the migration does not attempt an ownership-restricted DDL operation on Supabase-managed Storage.

The local web sign-in test returned from Google to TailorPath onboarding and initialized one customer profile in staging. Native clients are registered for `in.tailorpath.app`. Android uses the development certificate with SHA-1 `5E:8F:16:06:2E:A3:CD:2C:4A:0D:54:78:76:BA:A6:F3:8C:AB:F6:25`. The signed Android APK opened Google's native sign-in activity on the Pixel emulator. Completion of Android account sign-in and the iOS flow still need verification.

On the setup machine, the backend staging configuration is stored outside the workspace in `~/.config/tailorpath/staging/backend.env`. The ignored `frontend/.env` contains public configuration only. For local web development, run these commands in separate terminals from the repository root.

```bash
DOTENV_CONFIG_PATH=~/.config/tailorpath/staging/backend.env pnpm --dir backend dev
pnpm --dir frontend exec expo start --web --localhost --port 8081
```

Staging media operations and Auth erasure require a server-only Supabase key in the deployment secret store.

### Staging Android push notifications

The Firebase Android app is registered as `in.tailorpath.app` in `tailorpath-staging-b07f9`, with App ID `1:186729850560:android:15dc527d2b77c46d426f25`. Its SHA-1 and SHA-256 fingerprints match the staging development signing certificate. For `EXPO_PUBLIC_APP_ENV=staging`, Expo prebuild uses `frontend/firebase/staging/google-services.json` and copies it to `android/app/google-services.json`. Set `GOOGLE_SERVICES_JSON` to an environment-specific client config path when building against a different Firebase project.

On Android, the signed-in app asks for notification permission, registers the Firebase token and refreshes it as needed. The worker sends a generic update to eligible installations through FCM HTTP v1. Tapping the push opens the signed-in notification inbox. The queue checks account state and notification preferences before each send. Marketing notifications are excluded from this flow.

For the local staging worker, use `DOTENV_CONFIG_PATH=~/.config/tailorpath/staging/worker.env pnpm --dir backend worker:dev`. The file selects the staging Firebase project and points Application Default Credentials at the private service-account JSON outside the workspace. Hosted workers should authenticate with their deployment identity and use `FCM_PROJECT_ID`. Keep sender credentials outside the frontend and APK.

The local signed ARM64 staging APK is written to `frontend/dist/tailorpath-staging-android-arm64.apk`. Run the staging API on port `4100` and use `adb reverse tcp:4100 tcp:4100` on the test device. This local build uses the development certificate and permits cleartext traffic to its device loopback API. For distributed staging builds, set `EXPO_PUBLIC_API_BASE_URL` to the reachable HTTPS staging gateway and register the distribution certificate in Firebase and Google OAuth.

The signed APK initialized Firebase successfully on the Pixel emulator. Firebase accepted an HTTP v1 validation-only request from the staging worker. A device delivery test requires completing Google sign-in in the app and granting Android notification permission.

## 1. Environment Matrix

| Environment | Purpose | Supabase Project | API Host | Payment / Logistics Mode |
|---|---|---|---|---|
| **Local** | Developer machine (`pnpm dev`) | Local / Dedicated Dev Supabase | `http://localhost:4000` | Sandbox adapters |
| **Staging** | QA, EAS preview builds, partner UAT | `tailorpath-staging` | `https://api-staging.tailorpath.in` | Razorpay Test, Sandbox logistics |
| **Production** | Live customer & partner traffic | `tailorpath-prod` | `https://api.tailorpath.in` | Live Razorpay, Live logistics, Fail-closed validation |

Never share database instances, storage buckets, webhook secrets, or service-role keys across staging and production.

---

## 2. Backend Setup & Deployment

### 2.1 Configuration Validation
`backend/src/config/env.ts` validates all environment variables via Zod at process startup. In `NODE_ENV=production`, startup aborts immediately if required secrets (`DATABASE_URL`, `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_ROLE_KEY`, `RAZORPAY_WEBHOOK_SECRET`, non-localhost `CORS_ALLOWED_ORIGINS`) are missing or if `PAYMENT_PROVIDER=sandbox`.

### 2.2 Database Migration & Schema Sync
```bash
cd backend
pnpm install
pnpm db:build-schema      # Regenerates schema.sql deterministically from supabase/migrations/
# Apply to target Supabase PostgreSQL:
psql "$DATABASE_URL" -f schema.sql
# Apply idempotent canonical system reference seed (roles, categories, CAD & ₹50 rules):
psql "$DATABASE_URL" -f seed.sql
```

### 2.3 Container & Process Architecture
- `backend/Dockerfile` builds a multi-stage Node 24 Alpine production image running as non-root `node` user.
- **API Process (`node dist/server.js`):** Stateless Express 5 HTTP server exposing `/api/v1/*`, `/api/v1/health`, `/api/v1/ready`. Handles `SIGTERM` / `SIGINT` gracefully by draining HTTP connections and closing the `pg` pool.
- **Worker Process (`node dist/jobs/worker.js`):** Runs from the same compiled codebase, polling `outbox_events` and `background_jobs` via `FOR UPDATE SKIP LOCKED` for notifications, invoices, CAD exports, media processing, reservation cleanup, and reconciliation.

---

## 3. Frontend Setup & EAS Build Profiles

### 3.1 Local Development
```bash
cd frontend
pnpm install
cp .env.example .env
pnpm web          # Runs Expo web preview (admin + responsive prototype inspection)
pnpm android      # Runs Expo dev client on Android emulator/device
pnpm ios          # Runs Expo dev client on iOS Simulator (requires Xcode)
```

### 3.2 EAS Build Profiles (`frontend/eas.json`)
- **`development`:** Internal distribution with `expo-dev-client` enabled for native Google Sign-In, Skia, Reanimated, and Notifications debugging.
- **`staging`:** Internal preview APK / Ad-hoc IPA targeting `https://api-staging.tailorpath.in` and staging Supabase.
- **`production`:** App Store (`.ipa`) and Google Play (`.aab`) signed release builds with ProGuard/R8, Hermes bytecode, and production environment variables.

---

## 4. Backup, Restore, Release & Rollback

- **Backups:** Enable Supabase Point-in-Time Recovery (PITR) in production + daily logical snapshots stored in encrypted off-region storage. Quarterly restore drills restore into an isolated staging DB and run schema integrity verification.
- **Zero-Downtime Migration Rule:** Expand-and-contract migrations only. Never run destructive `DROP COLUMN` or locking `ALTER TABLE` statements in the same release that removes application reads.
- **Release Checklist:**
  1. All CI tests (`typecheck`, `lint`, `backend test`, `frontend test`, `expo-doctor`) green.
  2. Migrations reviewed & tested on staging snapshot.
  3. Deploy additive DB migrations -> deploy new API + Worker -> verify `/ready` -> release mobile binary / OTA update (`eas update` only for JS-only compatible changes).
- **Rollback Strategy:** Stateless API containers roll back immediately to the prior image tag; DB schema uses backward-compatible additive migrations so prior API versions remain operational while forward-fix SQL patches are authored.

## Phase 13 verified build procedure

These commands target the sibling repositories and a disposable loopback PostgreSQL instance. Node 24.18.0 and pnpm 11.21.0 were used. Use environment templates, isolated CI database credentials and public Expo test configuration. Staging and live provider accounts need independent secrets and data.

```bash
pnpm --dir backend install --frozen-lockfile
pnpm --dir frontend install --frozen-lockfile
pnpm --dir backend db:build-schema --check
pnpm --dir backend openapi:export --check
pnpm --dir backend cad:check
pnpm --dir frontend typegen --check
pnpm --dir backend lint
pnpm --dir backend typecheck
pnpm --dir backend test
pnpm --dir frontend lint
pnpm --dir frontend typecheck
pnpm --dir frontend test --runInBand --no-watchman
pnpm --dir backend build
EXPO_NO_DOTENV=1 pnpm --dir frontend exec expo export --platform all
```

For native PostgreSQL verification use `TAILORPATH_TEST_DATABASE_URL` with [the runner](../scripts/verify-postgres.mjs). The separate GitHub workflows build and upload CI artifacts identified by their source SHA. The cross-repository CAD and TypeScript contract commands above remain required for a paired release. Both workflows passed actionlint locally and contain only verification and build jobs.

## Phase 14 handoff requirements

- The read-only staging check identified PostgreSQL 17.12 and an earlier schema. Use a recoverable rehearsal before applying ordered migrations. Migration `0067` changes client/default application grants under the migration owner. Inspect actual direct grants, roles, views, Realtime and managed Storage after applying it. Migration `0068` builds a partial index and requires a lock window sized against the real job table.
- Configure `TRUST_PROXY_HOPS` for the verified topology. Block direct paths to a proxy-trusting API. Supply separate API and worker database logins, verified TLS, signing credentials and secret-store values. Leave demo fixtures confined to disposable test databases.
- Deploy backend and worker from the same verified source. Check liveness, schema compatibility, readiness, role boundaries, queue age and synthetic provider-endpoint receipt. Prepare rollback to a known compatible application build. Treat a database restore and provider replay as a coordinated recovery with finance and platform approval.
- Signed Android and iOS artifacts, credential and store governance, current policy approval, measured resource sizing, deployed observability, and hosted recovery exercise remain gates. [Release readiness](RELEASE_READINESS.md)
