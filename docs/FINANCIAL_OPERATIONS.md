# Financial operations

The existing commerce and service domains retain the shared transaction, settlement, and ledger records. The administrative permission boundary prevents support operators from opening finance queues. The refund job retains the original domain workflow, its provider idempotency key, provider response validation, and ledger reconciliation.

## Refund review and recovery

Use the finance refund queue to inspect the minor-unit amount, currency, original payment, and state. Send the review version returned with the row when recording independent approval. The application rejects a stale version and a refund exceeding the captured amount remaining. Reread the queue after a conflict before deciding again.

A lost provider response uses the same idempotency key on retry. When the provider refund ID is known, the worker checks that refund. Reconciliation against an unexpected payment reference is held for investigation. Existing processing refunds were backfilled from their current payment reference for compatible recovery. Audit any pre-existing processing row that lacks provider payment evidence before deployment. [Razorpay idempotent refund contract](https://hdfcbank-collectnow-docs.razorpay.com/api/refunds/normal-refunds-idempotent/).

Local PostgreSQL verification covered concurrent approvals, immutable terms, payment-reference drift rejection, repeated provider results, and a lost response using a provider fixture. Live account acceptance remains open. Settlement approval and independent statements are already present. Provider payout execution, reconciliation, commercial approval thresholds, and the centralized finance workspace remain open. [Returns and refunds](RETURNS_AND_REFUNDS.md) and [vendor settlements](VENDOR_SETTLEMENTS.md).
