# Administrative audit

Role requests, reviews, approvals, revisions, rejections, escalations, execution, session revocations, and account-wide access suspension use `public.audit_logs`. Events include actor, applicable platform roles, entity and identifier, timestamp, request ID, and a limited action payload. Role and session changes record their audit event in the same transaction as the change. Existing domain services retain their own audit events.

The administrative audit route requires its own permission. It projects attribution and event metadata and supports an exact entity filter. Sensitive payloads, raw verification evidence, session tokens, and payment credentials are omitted. The database forbids ordinary app and worker identities from updating, deleting, or truncating audit rows. An immutable row trigger guards updates and deletes.

Disposable PostgreSQL tests exercised the dedicated API role and authenticated Data API role. The test fixture used the production role names and explicit database grants. A database owner can manage the schema and triggers. Independent immutable archival and an approved retention schedule remain open.
