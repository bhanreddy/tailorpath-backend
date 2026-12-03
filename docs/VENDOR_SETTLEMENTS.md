# Vendor commission and settlements

Finance configures effective commission rules. Precedence is product scope, then vendor scope, then category scope, then latest effective start, creation time and ID. A vendor-category rule takes precedence over vendor-only. Order lines freeze the applicable policy. Orders without an applicable approved rule cannot be prepared for settlement.

Policies explicitly select discounted merchandise inclusive of tax or discounted merchandise excluding tax. Each settled line subtracts processed merchandise refunds, applies configured percentage and per-line flat fees, calculates commission tax, and includes shipping in vendor proceeds only if configured. Positive amounts round to the nearest paise. Preparation stops when deductions exceed proceeds.

Preparation requires delivery, expired return windows, captured online payment or verified COD remittance, and no pending return, unresolved dispute or relevant reconciliation exception. A different finance user approves the draft. Vendors see statements scoped to their workspace. These are internal operational records. There is no provider transfer in the approval path.

Razorpay Route supports linked accounts, the transfer of marketplace proceeds and settlement reconciliation. Production requires marketplace eligibility, onboarded linked accounts, contracts, accounting approval and confirmed provider access. The payout states after internal approval and the provider reconciliation loop remain open. [Razorpay Route](https://razorpay.com/route/), [fetch transfers for a settlement](https://razorpay.com/docs/api/payments/route/fetch-transfers-for-a-settlement/).
