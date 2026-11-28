# Authentication setup

## Supabase and Google

1. Choose a disposable or staging Supabase project and apply the ordered migrations. Configure `DATABASE_URL`, `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_SERVICE_ROLE_KEY`, `SUPABASE_JWKS_URL` and explicit `CORS_ALLOWED_ORIGINS`. Use the same project URL and publishable key in the Expo app.
2. Prefer asymmetric Supabase signing keys. Set the JWKS URL to the project's `/auth/v1/.well-known/jwks.json` endpoint. A legacy HS256 deployment uses `SUPABASE_JWT_SECRET` with the project issuer configured. Express pins the issuer, audience, expected algorithms and required claims.
3. In Google Cloud, create a Web OAuth client. Add the project's `https://<project>.supabase.co/auth/v1/callback` URL as an authorized redirect URI. Use that Web client ID in Expo and that client ID and secret in the Supabase Google provider.
4. Create Android OAuth clients for package `in.tailorpath.app` and the SHA-1 fingerprints of each debug, EAS and Play App Signing certificate you actually use. The Android OAuth client identifies the signed app. The app requests an ID token using the Web client ID. Add the iOS OAuth client for bundle ID `in.tailorpath.app` and set its client ID and reversed URL scheme in Expo. Configure the native audience IDs allowed by the Supabase Google provider. Check Supabase nonce handling against ID tokens issued to the installed Google SDK.
5. In Supabase Auth URL configuration, add the opted-in web origins with `/auth-callback` and the native confirmation URL `tailorpath://auth-callback`. Configure the app site URL and verify that the web host serves the SPA for deep links.
6. Enable manual identity linking in Supabase when enabling the link controls. A verified email can be automatically linked by Supabase. Establish the intended session before manually linking a different provider account.

References: [Supabase Google provider](https://supabase.com/docs/guides/auth/social-sign-in/auth-google), [Google OAuth client configuration](https://react-native-google-signin.github.io/docs/setting-up/get-config-file), [Expo plugin setup](https://react-native-google-signin.github.io/docs/setting-up/expo), [Supabase identity linking](https://supabase.com/docs/guides/auth/auth-identity-linking).

## Apple, email and phone

Enable Sign in with Apple for the App ID and provisioning profile, then configure the Apple provider with the bundle ID as an allowed audience. The native flow sends an SHA-256 nonce to Apple and the original nonce to Supabase. Configure SMTP and the supported confirmation settings for email changes. Configure an SMS provider and enable phone confirmation before exposing phone changes in a signed production build.

References: [Supabase Apple provider](https://supabase.com/docs/guides/auth/social-sign-in/auth-apple), [Supabase Auth](https://supabase.com/docs/guides/auth).

## Verification and lifecycle

JWT signatures and claims are verified with JOSE. The API checks the token's `session_id` against `auth.sessions`, confirms ownership and checks `not_after`. Provider bans and TailorPath account suspension are applied on the next protected request. Native and web sign-out call Supabase with local scope, then clear private query caches and remove Realtime subscriptions. Sign-out retries over a working connection if server revocation fails.

Verify the Google and Apple pickers, cancellation, callback allowlists, broken callback recovery, identity linking, email confirmation, phone OTP, provider logout and restart on the signed staging builds. Credentialed provider calls were unavailable in this workspace. [Supabase sessions and revocation](https://supabase.com/docs/guides/auth/sessions).
