# Digital entitlement engine

## Data ownership

The canonical decision is `digital_has_access(user, providerProject, environment, resource)`. Obtain the actor from verified Supabase Auth and the provider scope from server configuration. The resource must come from the authorized course, lesson or asset lookup. Access is the union of the actor’s currently effective sources.

- Direct grants have a beneficiary, explicit source and reference, optional sponsoring organization, time window, revocation timestamp and reason. An organization grant requires an active membership at access time. Direct grant provisioning remains a database-owner operation during Stage 10A.
- A verified purchase or subscription and the immutable resources covered by its SKU form independent access sources. Start time, expiry, current provider access state and freshness control the result. Refunded and disappeared transactions remain visible in history. Learning participation and progress live in separate records.
- Store-backed access currently requires a snapshot observed within 24 hours. The bounded sweep normally refreshes an eligible account hourly. That provisional setting caps the outage and missed-notification window. Long provider outages can temporarily lock previously owned content. A fresh validated snapshot can recover it.

Examples. When a membership expires, its included course becomes unavailable while an individually owned course remains accessible. When a company removes a learner, the organization grant stops authorizing access while a separate purchase and the learner’s history stay with their personal account.

## Enforcement

Raw Academy and billing tables and the entitlement functions are unavailable to direct Supabase clients. Restrictive Storage RLS requires server-issued delivery for `course-assets` and `purchased-patterns`, including a purchaser’s own UUID folder. The API role can query a verified actor’s sources. Reconciliation writes use the worker role and the authenticated webhook receiver can queue work only.

A lesson, download or CAD route must resolve the requested immutable resource and check this predicate on every protected request. It must also validate the publication or withdrawal state, any version pin, and the applicable license operation. Bind any signed URL to the exact checked object and use a short lifetime with private caching. The existing public short-video visibility and signing routes require a separate Academy integration before withholding premium media. This stage exposes neither premium lesson playback nor pattern delivery.
