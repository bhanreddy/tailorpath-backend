# Financial integrity verification

**NOT READY for production provider settlement.** The PostgreSQL harnesses exercise the current local commercial model with fixture merchants, providers and statements. [Native PostgreSQL results](phase13-verification/postgres17-suites.txt)

| Domain | Observed local result | Unverified or missing release scope |
| --- | --- | --- |
| Marketplace | Locked last unit, one winner, one capture from eight replays, late capture routed to reconciliation, partial refunds replay safely, balanced COD remittance, immutable document and approved settlement | Provider Test Mode, real payment cancellation, chargebacks, payout execution, settlement statements, tax classes and legal invoices |
| Technician repairs | Exact quote and spare-part checks, eight capture replays yield one ledger group, one warranty visit charge of zero, one late-capture refund, settlement hold on dispute | Provider-backed collection and refund, payment methods and warranty approval in sandbox |
| Hyperlocal tailoring | Quote award creates one ERP order. Pickup uses one inventory commit and one ledger capture. Store delivery requires valid tariff and package | Online tailoring advance and balance, commission and payout reconciliation |
| Studio | Exact fractional quantities, idempotent material receipts and immutable reference documents. Internal manual finance is implemented | Managed receipt/invoice acceptance and approved online collection. Separate partner revenue and platform fees in accounting review |
| Creator attribution | One attribution record, partial refund adjustment and revoked offer/tag handling | Commission policy, provider payouts, reserves and chargebacks |
| Academy, digital patterns and subscriptions | Fixture reconciliation checks independent grants, buyer binding, pending recovery and refund revocation | Store charges, statements, chargeback and net proceeds, access endpoints, courses and licensed CAD purchase |
| Institutional | Exact awarded quantities and PO price/size snapshots, independent approvals, budget reservation/release | Receipt, invoice matching, institutional AP, tax documents and settlement |

## Payment and inventory controls exercised

- Two last-item buyers produced one order and zero sellable units. The marketplace inventory suite accepted four adjustments under 12 concurrent requests and recorded eight replays without repeating the movement. Fractional replacement deducted 0.25 exactly.
- One late checkout capture and one linked refund record survived repeated delivery. Two approved partial refunds were booked after a fixture provider lost its response. The provider-refund identity and amount were validated before ledger application.
- Service contention created only one valid appointment. Hyperlocal pickup, quote acceptance and Studio receiving kept one authoritative outcome under concurrent retries.
- Test results establish fixture behavior. Provider amount and state mismatches, dispute and settlement recovery, complete shipping/receiving journeys and cross-domain account reconciliation still require authorized sandbox evidence.

Razorpay describes raw webhook signature verification, duplicate events and independent refund idempotency. Review the merchant's enabled event types and the actual statement flow before acceptance. [Razorpay webhook validation](https://razorpay.com/docs/webhooks/validate-test/) · [Razorpay security checklist](https://razorpay.com/security/checklist/)
