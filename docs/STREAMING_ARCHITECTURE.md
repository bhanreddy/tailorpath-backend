# Streaming architecture

Expo Video consumes Cloudflare HLS directly on Android and iOS. The browser uses the signed Cloudflare embedding endpoint for HLS. The API can issue a signed manifest, poster and embed URL with an eleven-minute expiry after an eligibility check. No provider API token is sent to the client. Browser progressive playback is exercised by the local fixture.

Media signatures are scoped to one provider asset. A takedown or block prevents future issuance immediately. A previously issued bearer URL can remain usable until expiration or provider-side deletion. Restriction and unpublication leave the asset available to authorized reviewers or owners. Permanent removal schedules provider deletion. [Cloudflare signed tokens](https://developers.cloudflare.com/stream/viewing-videos/securing-your-stream/)
