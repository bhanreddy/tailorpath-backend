# Returns, replacements and refunds

A buyer can cancel individual lines while the vendor order is confirmed or processing. Online cancellations refund the frozen allocation for the cancelled line. COD cancellations release inventory and reduce collectible vendor value. COD refunds after remittance require a separately approved payout-to-customer workflow.

Returns require a delivered, eligible line within its frozen return window. Cumulative requested quantity is bounded by purchased quantity. Operations review, receive and inspect. An approved refund is allocated against discounted merchandise using cumulative minor-unit differences. A replacement needs available stock, an actual carrier and AWB. An admin closes the replacement only with delivery evidence.

Refund amounts are locked against the applicable capture. Finance approval requires a different actor from the requester. The provider executes the stable refund operation and the database verifies payment reference, amount, currency and final status. Pending and failed actions surface in reconciliation. A retry of a processed refund cannot post twice. Returned-item physical disposition, customer evidence uploads and reverse-label issuance require additional workflows.
