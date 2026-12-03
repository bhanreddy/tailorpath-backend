# Authorization verification matrix

**Local verification · 1 December 2026**

| Boundary | Actor or mode | Verified local evidence | Remaining verification |
| --- | --- | --- | --- |
| Session identity | Missing token, wrong claim, expired session and valid user | `tests/api/identity.test.ts` checks signature, audience, issuer, expiration, revoked session and onboarding privileges | Hosted JWKS rotation, real OAuth callbacks, device refresh and logout |
| Tenancy | Owner, staff, invited recipient and unrelated user | `tests/api/identity.test.ts` checks active organization, invitation identity, lifecycle, unauthorized IDs and owner protection | Hosted PostgREST and Realtime policy acceptance |
| Direct Data API | anon and authenticated database roles | `tests/database/directDataApiGrants.test.ts`, `marketplaceRls.test.ts` and [upgrade evidence](phase13-verification/migration-upgrade.json) check default, explicit and narrow client grants | Verify role grants for actual managed migration owner, storage and publication configuration |
| Retail and services | Buyer, seller, dispatch and finance roles | Native PostgreSQL service and commerce suites exercise fixture actor scope and private fulfillment, refund and ledger write restrictions | Full resource ownership and export coverage for each route |
| Studio, local tailoring and B2B | Distinct organizations, branches, departments and assigned staff | Native suites cover Studio and garment access, stock and custody, confidential bids, RFQ awards and scoped purchase orders | Systematic branch coverage for every Studio resource and managed private documents |
| Video and digital media | Viewer, creator, other account and direct Storage role | Native suites check visibility, duplicate queue work, digital account binding, resumption and direct object access | Hosted signed URLs, delivery, cache TTL, copyright, captions and moderation operations |
| Administrative workspace | AAL1, AAL2, stale step-up, requester, reviewer, executor and scoped reviewer | Native admin suite uses `tailorpath_api`; verifies two-person approval, changed terms, replay, session revocation, masking and denied writes. Browser fixture verified MFA and independent operator review and execution | Real managed TOTP, revocation timing, access escalation and daily ops training |
| Local frontend state | Signed-out public browser | [Web evidence](../../frontend/docs/VISUAL_QA_REPORT.md) covers signed-out admin and Studio routing. Source uses user and organization cache keys. | Same-device multi-account switch, logout with queued drafts, hardware back, isolated subscriptions and permission loss in native builds |

## Privileged access boundaries

The Express API and queue workers use separate scoped PostgreSQL roles. Several local domain harnesses run setup and SQL assertions as a disposable database owner. The admin harness separately sends HTTP requests using `tailorpath_api`. Supabase service-role credentials are reserved for server operations such as resolving eligible private documents and account erasure. Domain handlers and signed URL issuance must bind the current actor and resource before service-role use. [Local PostgreSQL results](phase13-verification/postgres17-suites.txt)
