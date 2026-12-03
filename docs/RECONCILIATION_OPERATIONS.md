# Reconciliation operations

Commerce already owns the payment and refund reconciliation dataset. Read verified payment and provider-intent state in **Commerce administration → Payments** and inspect discrepancies in **Exceptions**. Finance permissions and administrative assurance apply to these routes.

For a failed refund response, use the existing job and provider reference. When an ID is already recorded, the worker reads that refund at the provider. Otherwise a retry uses the original refund ID as the provider idempotency key. Compare the original payment reference, amount, currency and reported status before closure. An approval bound to a changed provider reference requires finance investigation. Record evidence in the existing reconciliation workflow.

The local PostgreSQL check exercised capture replay, duplicate refund deliveries and lost-response recovery with a provider fixture. Merchant statements, provider payouts and external reconciliation acceptance remain open. [Financial operations](FINANCIAL_OPERATIONS.md) and [payment architecture](PAYMENT_ARCHITECTURE.md).
