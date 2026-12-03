# RFQ engine

An RFQ derives from an approved requisition version with a live budget reservation. The buyer controls open, restricted or direct sourcing. Open requests are visible to eligible verified suppliers. Restricted requests need an explicit invitation list. Direct requests select one eligible supplier. Drafts are private to the buyer.

Publication opens the response window. A bounded worker sweep closes expired windows. Submission commands enforce the deadline even if the worker has yet to run. A specification amendment creates a new version and notifies invited suppliers and prior bidders. Quantities, campuses, size totals and the approved spending limit remain pinned. Changes to those values need new requisition approval. A buyer can cancel a request before an allocation and release the requisition reservation.

Allocation locks the RFQ and the budget rows, checks the current bid version and available spend, and enforces both the supplier’s offer quantity and the remaining buyer quantity. Split awards preserve signed-off sizes for each campus. Fully allocating a line can take its exact remaining size map. A partial allocation needs explicit sizes when approved sizes exist. Retried allocation commands return the original award. Awards are supplier selections. The purchase order uses a separate approval and issue workflow.
