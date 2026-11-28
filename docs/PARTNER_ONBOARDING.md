# Partner onboarding

The organization owner starts an application for the corresponding tailoring, boutique, store or vendor business. Technician, creator and trainer applications use the individual's profile. Vendor forms capture GSTIN only where applicable and provide a registration reference field where relevant. Home-based tailors can provide portfolio images without corporate registration. Settlement verification belongs to the payment provider integration.

## State machine

`draft → submitted → under_review → approved | rejected | changes_requested`

A correction or re-verification request enables editing and resubmission. Submitted and editable applications can be withdrawn. Review operators may suspend an approval or require re-verification. Decisions require an authorized operator and a reason. SQL locks the application and validates the transition. Approval, grant activation, status history, audit history and the in-app notification commit together.

## Files

Verification files use the private `verification-documents` bucket. Express accepts JPEG, PNG and PDF up to 10 MiB. Portfolio uploads accept images. Each upload gets a scoped random path and a tracked record. Files are checked for type signatures and size. A new file becomes available only after storage accepts it and the application is still editable. A successful replacement marks the old document for cleanup. Reviewers access submitted documents through audited 60-second signed preview links. These links remain bearer links for their short lifetime.

Schedule `node dist/jobs/identityMaintenance.js` with the server environment and Storage service key. A run processes up to 100 due objects, reports failed deletions and retries on the next run. Keep the existing worker running for retryable removal of replaced public avatars and organization logos. Pending uploads are eligible for deletion after one day. Removed and replaced objects are eligible immediately. Rejected or withdrawn attachments are eligible after 30 days. The approved-file retention period needs an authorized policy. If an upload failed, remove its incomplete row from the draft and select the file again.

A manual review records TailorPath's partner decision. Provider-backed identity checks, automated malware scanning, and external verification or settlement certification require separate integrations. Do not collect Aadhaar or bank details in this flow.
