# Institutional bulk fulfillment

**Current status · planned.** Purchase orders retain the split across buyer delivery locations. Packing, shipment plans, carrier integration and partial dispatch need implementation. [Purchase orders](PURCHASE_ORDER_ARCHITECTURE.md) · [Existing logistics](LOGISTICS_INTEGRATION.md)

Gate dispatch against accepted production quantities and approved destination allocations. Keep each shipment and package version traceable to purchase order lines, batches and the packing evidence. Preserve the unshipped and undelivered balances separately.

For a 2,000-unit order receiving 1,200 pieces, the remaining delivery requirement is 800. Once a campus receives its allocated quantity, route any reallocation through the authorized order or delivery amendment.
