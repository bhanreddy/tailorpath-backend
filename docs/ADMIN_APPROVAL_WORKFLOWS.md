# Administrative approvals

## Operational role changes

An authorized requester provides a target account, operational role, scope, reason, and idempotency key. The record expires after 24 hours. PostgreSQL binds approval to the target, exact role permission set, operation, scope, and expected existing grant. A different request body requires a new request and independent review.

A second actor records review and can approve, reject, request a revision, or escalate. Review and approval are recorded separately and use the same reviewer in the current policy. A third actor executes the approved request. The target cannot participate in its own request. A new grant requires a verified authenticator on the target account. Execution reacquires locks, checks permission of the requester, approver, and executor, verifies the exact role configuration and expected grant, and records the role change and audit event atomically. A changed grant or role permission set produces a terminal `stale` outcome. An expired request cannot execute. A retry by the original executor returns the executed state without applying the role or recording it again.

Requester, approver, executor, and target are separate identities. Governance and bootstrap roles are provisioned by the database custodian under the initial access procedure. The workflow exposes operational roles only.

## Refund approvals

The commerce refund queue displays the amount, currency, provider payment reference, and review version. The approval command requires that exact version and holds the payment and refund rows while revalidating the payment. The original requester cannot approve the refund. Queueing and audit logging are atomic. Approved commerce refund terms and the approved provider payment reference are protected in PostgreSQL. The recovery worker refuses to initiate or reconcile a refund against a changed payment reference. [Financial operations](FINANCIAL_OPERATIONS.md).
