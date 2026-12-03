# Institutional manufacturing

**Current status · planned.** Purchase order acknowledgement and a version-specific sample gate provide inputs to a future Tailor Studio manufacturing release command. The institution owns the commercial record. The supplier owns production assignments and materials within its authorized organization. [Tailor Studio architecture](TAILOR_STUDIO_ARCHITECTURE.md) · [Purchase orders](PURCHASE_ORDER_ARCHITECTURE.md)

A release command should verify the effective order, applicable contract approvals and any advance or sample requirement, along with confirmed quantities, materials, and capacity. Create work orders from immutable approved line allocations under a replay-safe operation. Use validated Cutting CAD templates only where professional validation covers the garment and use case. [CAD template governance](CAD_TEMPLATE_GOVERNANCE.md)

For a 2,000-unit commitment, batch allocations must reconcile back to approved sizes and destinations. A 500-unit batch with 30 pieces sent for rework should still account for 500 pieces after the rework decision.
