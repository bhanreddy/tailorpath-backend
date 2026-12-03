# Phase 13 release readiness

**Overall · NOT READY · 1 December 2026**

There is no approved release candidate. The tested worktree is identified by the [source and build manifest](phase13-verification/snapshot.json). The source still needs review and paired commits, hosted staging migration and verification, and commercial sign-off. Phase 14 requires explicit authorization.

| Area | Verdict | Basis |
| --- | --- | --- |
| Authentication | NOT READY | Current managed OAuth, refresh, account switching and administrative assurance require signed-device and hosted proof |
| Marketplace | NOT READY | Local catalog and stock evidence exists. Hosted catalog, rights, permissions and seller acceptance are incomplete |
| Commerce | NOT READY | Razorpay Test Mode, courier, dispute and settlement end-to-end work remains |
| Services | NOT READY | Local lifecycle tested. External charges, dispatch, private documents and field-device evidence are pending |
| Tailor Studio | NOT READY | Branch and device acceptance, finance, custody and hosted document workflow remain |
| Cutting CAD engine | READY WITH CONDITIONS | Internal geometric evaluation only, under the current restrictions and with reproducible engine build |
| Reference Panels | READY WITH CONDITIONS | Internal reference geometry evaluation. Native profiling and physical print evidence remain |
| Princess Cut Saree Blouse | NOT READY | Experimental preview. Licensed drafting, fitting and print evidence absent |
| Straight Cut Kurti | NOT READY | Experimental preview. Licensed drafting, fitting and print evidence absent |
| Tailored Formal Shirt | NOT READY | API preview is restricted. Drafting and validation evidence absent |
| Basic fitted blouse | NOT READY | Requirements and governance are present. Independent construction and garment fit remain open |
| Hyperlocal commerce | NOT READY | Managed geospatial, private asset, logistics and commercial boundaries remain |
| Short-video ecosystem | NOT READY | Live processing and delivery, real devices and staffed moderation are pending |
| Academy | NOT READY | The learning, assessment and certification journey is incomplete |
| Digital pattern marketplace | NOT READY | Store sales, device restore, licensed import and export workflow are incomplete |
| Institutional commerce | NOT READY | End-to-end manufacturing, inspection, receipt, invoice and payment are incomplete |
| Partner workspaces | NOT READY | Managed onboarding and capability checks, branch roles and ordinary operator acceptance are incomplete |
| Super Admin | NOT READY | Local MFA, privileges and approvals passed. Managed proof and operational scope are incomplete |
| Financial integrity | NOT READY | Local invariants pass. Real provider ledgers, statements, chargebacks and payouts are unverified |
| Security | NOT READY | Database ACL correction requires hosted staging acceptance. Several device and tenant edges remain unverified |
| Database | NOT READY | Local migration upgrade passed. Managed migration, rollback and RLS/Realtime acceptance pending |
| Native Android | NOT READY | Native bundle export passed. Current signed install, OAuth, checkout and representative-device metrics pending |
| Native iOS | NOT READY | Native bundle export passed. Signing, install, OAuth, notifications and store acceptance pending |
| Responsive web | READY WITH CONDITIONS | Internal loopback demo and public routing checks. Authenticated and hosted QA remain |
| Performance | NOT READY | Read benchmark and one SQL improvement measured locally. Target workload and native evidence incomplete |
| Accessibility | NOT READY | Shared token tests and partial browser verification. Full keyboard and assistive technology acceptance pending |
| Infrastructure | NOT READY | Verification workflow definitions present. Hosted CI, release topology and alerting unverified |
| Backup and disaster recovery | NOT READY | Local fixture restore exercised. Managed database, Storage object restore and failover remain |
| Overall production release | NOT READY | Staging, critical workflows, financial evidence and signed releases remain blocked |

## Restricted capabilities

Checkout, COD, online service payments, digital stores, invoice issuance and provider video hosting are controlled by the existing environment flags and provider requirements. Production CAD template distribution is governed by review evidence. Provider payouts, end-to-end Academy, licensed digital CAD purchase and post-sample institutional workflows have no approved release path. Any restricted initial scope requires explicit product-owner approval and secure enforcement.

## Commercial and regulatory decisions

- App owners must approve refund, cancellation, warranty, partner, instructor, commission, copyright, moderation and pattern-license terms. Confirm consumer and marketplace disclosure before onboarding merchants. Confirm Apple and Google policy treatment for physical services and digital purchases, account deletion and UGC. [Apple App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) · [Google Play Payments policy](https://support.google.com/googleplay/android-developer/answer/9858738?hl=en-IN) · [Google Play developer policies](https://support.google.com/googleplay/android-developer/answer/18265346?hl=en-GB)
- Privacy and legal owners must approve retention, erasure, incident notice and institutional information involving minors against the applicable Indian requirements and commencement dates. Finance must approve India GST and e-commerce collection treatment, invoicing and statutory reconciliation. [Digital Personal Data Protection Rules](https://www.meity.gov.in/documents/act-and-policies/digital-personal-data-protection-rules-2025-gDOxUjMtQWa?pageTitle=Digital-Personal-Data-Protection-Rules-2025) · [Commencement notification](https://www.meity.gov.in/static/uploads/2025/11/c56ceae6c383460ca69577428d36828b.pdf) · [CBIC GST references](https://cbic-gst.gov.in/sectoral-faq.html)
- The pattern owner needs an independent pattern-maker to accept licensed drafting manuals, dimensions, physical sample fit and true-scale printer results before any garment gets a production designation.

## Phase 14 release gates

1. Review the paired source revisions and require green remote verification, schema/contract integrity, provider evidence and signed installable artifacts.
2. Rehearse managed migration and restoration with isolated Storage. Verify RLS across independent organizations, device sessions, administrative MFA and operator approvals.
3. Complete money and inventory invariants with provider Test Mode and controlled domains. Close all release-blocking P0 and P1 items for the approved scope.
4. Complete staging observability, failure drills, accessibility, device QA and named operational ownership. Repeat checks after restricted scope and commercial approvals.

[Production audit](PRODUCTION_READINESS_AUDIT.md) · [Provider status](EXTERNAL_INTEGRATION_STATUS.md) · [Deploy and rollback procedure](DEPLOYMENT.md)
