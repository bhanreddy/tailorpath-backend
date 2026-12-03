# Studio finance

Amounts are integer INR minor units. The server captures prices and inclusive tax allocation per garment and sums those lines exactly. Active receivables equal non-cancelled billable lines less unreversed payments and any legacy amount on the order. Recording a manual instalment rejects overpayment. Reversals keep the original receipt and add offsetting journal entries. Transfer references are unique per order and method. A new cash entry requires the caller to confirm the physical transaction because cash has no provider reference.

The ledger balances Studio cash/bank accounts against customer receivable separately from marketplace commission and provider accounting. Studio financial reports display historical delivered value, incoming receipt amounts, reversed amounts, paid expenses and current outstanding balances. Profit remains unavailable while cost completeness cannot be established.

A finance member can issue an immutable receipt, order statement and final operational bill. A unique document key deduplicates issuance, and a per-business locked sequence allocates the reference. The worker writes PDFs to the private invoices bucket. An authorized link is valid for two minutes. Reversed receipt documents are no longer eligible for a new link.

Managed Storage, verified statutory invoice controls, approved merchant payments, refund/credit policy, finalized document language/font coverage, expense evidence, labour accounting, bank reconciliation and comprehensive accounting remain open.
