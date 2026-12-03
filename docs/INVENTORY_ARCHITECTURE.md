# Inventory architecture

Inventory is keyed by seller SKU and location. Both composite foreign keys carry the vendor ID. A SKU can supply both retail and wholesale offers. Legacy balances remain separate in named migration locations so existing references and reservations stay intact.

```text
sellable = max(0, physical - reserved - damaged - safety)
physical >= reserved + damaged
```

Quantities are exact decimals and use the variant’s canonical inventory unit. Count units require whole stock. Length and mass conversions use declared unit factors, and a package has an explicit number of inventory units. For example, two packs of ten needles consume twenty pieces. A 1.25 m fabric cut consumes 1.25 m when the inventory unit is meters. A conversion that cannot be represented exactly at the supported precision is rejected.

Every operator change uses the stock transaction. Initial entry, receipts, signed adjustments, counted corrections, damage, damage recovery, threshold changes and transfers create movements and update versions. A transfer locks rows in location UUID order and writes two movements. A threshold crossing creates an in-app alert for the active workspace owner. A read-only dashboard exposes the current low-stock and stockout counts.

Send a UUID `Idempotency-Key` for each stock command. Retrying the same key and payload returns the original movement. Reusing it for a different payload returns a conflict. A supplied version must match the current balance. Seller synchronizers can read balances changed since an inclusive timestamp and deduplicate by balance ID and version. The movement history retains changes and resulting balances.

Phase 04 allocation should lock candidate SKU/location balances in the same order, re-evaluate sellable quantities, persist exact reserved quantities with an order reference, and write reserve/release/fulfillment movements. Phase 03 exposes adjustments, transfers and quotes. Existing legacy reservation helpers remain available to their established callers.
