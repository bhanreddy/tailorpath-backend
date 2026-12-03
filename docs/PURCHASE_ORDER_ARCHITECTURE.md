# Purchase order architecture

An accepted award can create one purchase order draft. The immutable version snapshots the exact requisition allocation, quote and specification versions, approved sizes, per-line delivery address, buyer billing address, unit prices, stated tax, terms and totals. The supplier cannot see the purchase order until issuance.

A buyer submits the draft. A different authorized approver within their financial limit must approve it. The requester, award actor and purchase order author are ineligible. An authorized buyer can issue the approved order. Only the eligible supplier organization can acknowledge it. Audit events record decisions and state changes. The sample indicator is separate from purchase order status.

The workflow does not automatically make payments, modify stock or release manufacturing. Contract execution, amendments and cancellation after an award need approved commercial policies and additional implementation. Issuance and acknowledgement are application records. Their legal effect and any signature requirement are separate rollout decisions.
