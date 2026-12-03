# Digital finance

Stage 10A reconciles digital access and keeps a deduplicated provider event register, normalized store transaction references and audit history. These records are inputs for finance. RevenueCat access state and indicative prices do not establish settled amounts.

The existing ledger in `financial_ledger_entries` and its balanced transaction groups remain the accounting destination. Before posting digital entries, finance must reconcile actual provider statement records, accounting currency, gross and fee components, applicable taxes, refund or chargeback adjustments and net proceeds. Use idempotent journal references keyed to a confirmed statement line. Keep creator payable distinct from payout settlement. [Existing ledger](FINANCIAL_LEDGER.md)

Examples. A refunded store record revokes the relevant purchase entitlement after provider reconciliation. Book the corresponding financial adjustment from the confirmed refund evidence. A subscription renewal can extend course access before the proceeds are known. Instructor liabilities depend on the approved allocation rule and confirmed revenue inputs.

Open decisions include merchant of record, tax treatment by storefront, rounding, fees, timing and FX, subscription allocation, approved contributor splits, pattern commissions, chargeback reserve and clawback rules, and payout eligibility. Digital ledger import, creator payable accrual and payouts are gated. No fallback through physical payment, a wallet or estimated earnings was added.
