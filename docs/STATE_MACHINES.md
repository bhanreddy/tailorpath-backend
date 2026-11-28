# TailorPath Transactional State Machines

Every critical lifecycle in TailorPath is enforced server-side via an explicit transition table inside a PostgreSQL transaction (`SELECT ... FOR UPDATE`), persisting an immutable status history record and emitting a domain outbox event.

---

## 1. Product Order State Machine (`orders` & `vendor_orders`)

```mermaid
stateDiagram-v2
    [*] --> pending_payment
    pending_payment --> confirmed : Payment captured / COD verified
    pending_payment --> cancelled : Timeout / User cancel / Payment failed
    confirmed --> processing : Vendor acknowledges
    confirmed --> cancelled : User or Admin cancel (before packed)
    processing --> packed : Label & package ready
    packed --> shipped : Carrier handover
    shipped --> delivered : Carrier POD confirmed
    shipped --> delivery_failed : Undeliverable / RTO initiated
    delivery_failed --> shipped : Re-attempt delivery
    delivery_failed --> cancelled : RTO completed + refund
    delivered --> return_requested : Within return window
```

- **Actors & Ownership:** Customer can cancel only in `pending_payment` or `confirmed` (before `packed`). Vendor transitions `confirmed -> processing -> packed -> shipped`. Carrier webhook / Ops transitions `shipped -> delivered | delivery_failed`.
- **Compensation:** Cancellation before capture releases stock reservations (`inventory_reservations`); cancellation after capture triggers idempotent refund + ledger reversal.

---

## 2. Service Booking State Machine (`service_bookings`)

```mermaid
stateDiagram-v2
    [*] --> requested
    requested --> assigned : Dispatcher / Auto-match selects technician
    requested --> cancelled : Customer cancels
    assigned --> accepted : Technician accepts job
    assigned --> requested : Technician rejects / SLA timeout (requeue)
    accepted --> scheduled : Slot confirmed
    scheduled --> en_route : Technician starts travel
    en_route --> arrived : Arrival OTP verified
    arrived --> inspection : Diagnostic started
    inspection --> quote_pending : Repair quote submitted
    inspection --> completed : Inspection-only / no repair needed
    quote_pending --> quote_approved : Customer approves + authorizes payment
    quote_pending --> cancelled : Customer declines repair (visit fee settles)
    quote_approved --> in_progress : Repair work active
    in_progress --> completed : Completion OTP + warranty issued
    completed --> disputed : Customer files dispute within warranty
    disputed --> refunded : Ops resolution
```

- **Key Guardrails:**
  - `requested -> cancelled` within configured cutoff refunds visit fee; late cancellation applies configurable cancellation rule.
  - `en_route -> arrived` requires customer 4-digit OTP or verified check-in.
  - `quote_pending -> quote_approved` requires explicit customer approval AND payment intent/authorization for delta amount.

---

## 3. Tailoring Order State Machine (`tailoring_orders`)

```mermaid
stateDiagram-v2
    [*] --> draft
    draft --> confirmed : Measurements & price confirmed
    confirmed --> cutting : Assigned to cutter / CAD attached
    cutting --> stitching : Assigned to tailor staff
    stitching --> trial : Ready for customer fitting
    trial --> alteration : Customer requests fit adjustments
    alteration --> trial : Re-trial scheduled
    alteration --> ready : Adjustments complete
    trial --> ready : Fit approved
    stitching --> ready : No trial required
    ready --> delivered : Final balance settled & handed over
    draft --> cancelled : Cancelled
    confirmed --> cancelled : Cancelled (advance refund/forfeit per policy)
    confirmed --> on_hold : Fabric unavailable / customer pause
    on_hold --> confirmed : Resumed
```

- **Org Isolation:** Only active members of `tailoring_orders.tailor_business_id` with `studio.orders.write` permission may advance production states.

---

## 4. Payment Transaction State Machine (`payments`)

```mermaid
stateDiagram-v2
    [*] --> created
    created --> pending : Provider order/intent initialized
    pending --> authorized : Customer completed auth (webhook/verify)
    authorized --> captured : Funds captured (or auto-capture)
    pending --> failed : Provider failure / timeout
    created --> cancelled : Checkout abandoned before attempt
    pending --> cancelled : Explicit cancel
    captured --> partially_refunded : Partial refund settled
    captured --> refunded : Full refund settled
    partially_refunded --> refunded : Remaining balance refunded
    captured --> reconciled : Matched in settlement batch
```

- **Rule:** Client SDK callbacks move UI to `"verifying"`, never to `captured`. Only verified provider webhooks or server-to-server payment fetch transitions `authorized` / `captured`.

---

## 5. Return Request State Machine (`return_requests`)

```mermaid
stateDiagram-v2
    [*] --> requested
    requested --> under_review : Ops/Vendor reviews evidence
    under_review --> approved : Return eligible
    under_review --> rejected : Policy ineligible
    approved --> pickup_scheduled : Reverse logistics booked
    pickup_scheduled --> received : Warehouse/Vendor received item
    received --> inspected : QC passed / noted
    inspected --> refund_initiated : Idempotent refund triggered
    refund_initiated --> resolved : Refund / replacement completed
```

---

## 6. Partner Application State Machine (`verification_requests`)

```mermaid
stateDiagram-v2
    [*] --> draft
    draft --> submitted : KYC docs + bank/GST submitted
    submitted --> under_review : Reviewer assigned
    under_review --> approved : Partner activated publicly
    under_review --> rejected : Rejection reason recorded
    rejected --> submitted : Partner re-submits corrected docs
    approved --> suspended : Policy violation / SLA breach
    approved --> reverification_required : Expiring KYC / category upgrade
    reverification_required --> under_review : Docs updated
    suspended --> under_review : Appeal submitted
```

- **Rule:** Vendors and Technicians remain hidden from public marketplace/booking pools unless `verification_status = 'approved'` AND `is_active = true`.
