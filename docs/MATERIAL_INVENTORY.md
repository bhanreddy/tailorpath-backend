# Studio material inventory

Business stock has physical on-hand and reserved balances. Available stock is their difference. Movements use exact decimal quantities and update locked rows with an immutable event. Receiving and adjustments affect physical stock. Reserving and releasing affect allocations. A consumption event reduces the allocation and on-hand balance. Discrete units require whole quantities.

Customer custody has a separate ownership ledger. Receipt, allocation, release, consumption and return do not touch business stock. For example, receiving 3 m, allocating and consuming 2 m, then returning 1 m leaves zero unallocated customer material and changes the business stock by 0 m.

Marketplace goods receipt requires a delivered TailorPath checkout line belonging to the current purchaser, a compatible stock item in the active workspace and no conflicting return. It uses the frozen order line quantity and a global unique source-line key. The first authorized receipt attaches a delivered personal checkout line to a Studio workspace. An organization-owned checkout, split goods receipts and automatic stock reconciliation if a return is initiated after receipt are pending.
