# Academy architecture

Stage 10A establishes a digital product and access boundary around the existing Academy foundations. The initial `courses`, `course_modules`, `course_lessons` and enrollment records remain in the schema. Their original course SKU fields, pattern purchases and single-row entitlements have no authority in the new purchase path.

The next learning implementation needs stable course identifiers with immutable published curriculum versions, pinned per-enrollment progress, an assessment and assignment boundary, private notes, and a completion service that can authorize certificate issuance. Use the existing approved creator identity and partner application infrastructure for instructor eligibility, with separate Academy publishing permissions and moderation. [Creator ecosystem](CREATOR_ECOSYSTEM.md) · [Partner onboarding](PARTNER_ONBOARDING.md)

Phase 09 provides resumable upload, media jobs, Cloudflare signing and a short-video player. Premium lessons need private media associations and a checked signing path shared with the existing provider. The lesson player must share lifecycle coordination with the Learn feed. Academy and pattern delivery stay gated until managed private Storage, entitlement and media acceptance are proven.

Examples. A learner enrolled in a published version retains its lessons and progress when a teacher drafts a later version. A publicly visible short tutorial can link to a paid course, while the lesson itself uses a protected media association.

[Digital billing](DIGITAL_BILLING.md) · [Entitlement engine](ENTITLEMENT_ENGINE.md) · [Phase 10 report](PHASE_10_IMPLEMENTATION_REPORT.md)
