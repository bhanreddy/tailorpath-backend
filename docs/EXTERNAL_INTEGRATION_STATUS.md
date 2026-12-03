# External integration status

**1 December 2026.** Provider credentials are represented by availability and environment only. Local fixtures do not authorize external financial or customer operations.

| Integration | Status | Environment and evidence | Configuration, recovery and owner |
| --- | --- | --- | --- |
| Supabase PostgreSQL | PARTIALLY VERIFIED | Local 17.12 and 18.3. Read-only authenticated staging query confirmed 17.12 and earlier schema | Migrate an isolated managed staging copy and verify RLS, pooling and PostGIS. Database owner |
| Supabase Auth | PARTIALLY VERIFIED | Staging project configuration and historical Google web proof. Current fixture JWT, revocation and TOTP tests | Managed Google, Apple, callback, refresh, logout and native acceptance. Identity owner |
| Supabase Storage and Realtime | PARTIALLY VERIFIED | Storage metadata and policy shim. Signed media and private access unit/domain tests | Real pending objects, private links, erasure, Realtime policies and backup. Database and media owners |
| Google Sign-In | PARTIALLY VERIFIED | Staging Android debug and iOS client configurations documented. Current release flow unverified | Distribution fingerprints, OAuth publishing, universal links and device callbacks. Mobile identity owner |
| Sign in with Apple | BLOCKED | Expo module and iOS entitlement declarations | Team provisioning, Apple credentials, native callback and token revocation test. Mobile identity owner |
| Razorpay payments and refunds | PARTIALLY VERIFIED | Local fixture credentials only. Signatures, duplicates, ambiguity and refunds tested against fixtures | Merchant Test Mode, provider event and statement reconciliation. Payments owner |
| Marketplace payouts | BLOCKED | Ledger and independent approvals exist locally | Payout provider approval, production accounts, beneficiary onboarding, chargeback and payout failure. Finance owner |
| Shiprocket | PARTIALLY VERIFIED | Adapter source and local shipment state. No end-to-end provider run | Sandbox account, signed provider messages, tracking, reverse logistics and escalation. Fulfillment owner |
| Maps | PARTIALLY VERIFIED | Mapbox adapter and explicit local geography fallback. Local function suite without PostGIS | Test key and managed geospatial plans. Restrict key and validate quota/recovery. Geography owner |
| Cloudflare Stream | PARTIALLY VERIFIED | Local signed event and reconciliation fixtures. No real upload and delivery run | Account, API and signing credentials, webhook receipt and actual external delivery. Media owner |
| Email, SMS and WhatsApp | NOT CONFIGURED | Potential adapters or templates. App-controlled delivery evidence absent | Transactional sender, templates, consent, delivery callbacks and suppression. Messaging owner |
| FCM push | PARTIALLY VERIFIED | Existing staging setup and validation-only request documented. Current SQL queue and ownership pass | Confirm on-device delivery and revocation, production ADC role and iOS plan. Mobile operations owner |
| Apple and Google digital billing | BLOCKED | Local RevenueCat-shaped fixture reconciliation. No signed store checkout | Store products, test accounts, purchase restore, signed events, finance statements and commercial policy. Mobile and finance owners |
| Observability and hosting | NOT CONFIGURED | Pino, health endpoints and worker metadata are present. No active production service validated | Protected hosting, central logs, alerts, tracing, crash reporting and escalation delivery. Platform owner |
| Document generation | PARTIALLY VERIFIED | Local PDF outputs and immutable metadata for eligible domains | Approved font and statutory content, managed Storage delivery, CAD printer scale and retention. Domain owners |

Production configuration remains unverified across all external providers. Assign the named responsibilities to people or rotation roles before approval. [Deployment](DEPLOYMENT.md) · [Release gates](RELEASE_READINESS.md)
