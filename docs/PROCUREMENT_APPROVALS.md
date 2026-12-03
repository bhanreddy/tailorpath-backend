# Procurement approvals

The owner assigns capabilities to existing active memberships. Approver and finance assignments require explicit INR minor-unit limits. Grant updates revoke the historical assignment and create a replacement. A removed and rejoined staff member requires a current assignment tied to the new membership date. The owner cannot add an approval assignment for their own account.

Each rule has an optional department, optional category, minimum amount, ordered stages and expiry. Within a stage, eligible authorized approvers and finance managers can act independently. The next stage opens when every earlier step is complete. Each reviewer may decide on at most one step per requisition version. The requester and version author cannot approve it. Each approval freezes the active assignment and its spending limit. The rule selection gives department specificity precedence, then category specificity, then the greatest eligible minimum. Replacing a rule affects later submissions.

At final approval, the transaction locks the applicable organization and department budget rows in UUID order, verifies availability and reserves the full amount. An organization budget is mandatory. A department with configured budgets also needs a period covering the request’s budget date. Budget periods use inclusive start and exclusive end dates, evaluated against the India business date at submission. Approved requisition reservations and sourcing commitments are separate from invoiced and paid spending.

Examples. Two requisitions each request ₹600 against ₹1,000 of available funds. One can reserve ₹600 and the other gets a conflict. A ₹900 request routed to an authorized approver and then finance remains pending after the first decision, and a reviewer capped at ₹500 cannot approve it.

The worker expires overdue approvals, and write commands enforce the deadline even while the worker is delayed. Delegation, escalation and automated budget amendment remain pending.
