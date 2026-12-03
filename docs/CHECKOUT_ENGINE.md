# Cart and checkout

The signed-in cart supports add, update, remove, clear active lines, save for later, historical reorder and coupon selection. A guest cart stays on the device. After authentication one stable merge key deduplicates retries. Conflicting inputs under the same key return a conflict. Rejected guest lines remain available for correction.

Every quote reuses the Phase 03 SKU rules, exact quantities and tiers. Currency values and quantities leave the API as decimal strings. PostgreSQL stores quantity as numeric and money as integer INR minor units. Merchandise extension and inclusive GST use numeric half-up rounding for nonnegative values. Line-level discount and delivery allocations use deterministic cumulative integer differences, so their sums exactly equal the totals. Tax is already included in the customer total.

Quote creation validates selected lines, address, coupon and serviceability. Confirmation recomputes the complete snapshot and rejects a changed cart version, price, coupon, delivery selection or address. Quotes expire after 15 minutes. Orders are created only after stock locks and a new 15-minute payment deadline. A zero-total basket currently requires a different approved payment arrangement.

One coupon applies per checkout. Eligibility includes effective period, buyer, vendor, category hierarchy, product, quantity, minimum, wholesale eligibility and first order. Coupon rows serialize last-use claims. Flat and percentage benefits are capped to eligible merchandise. A free-shipping rule applies to a vendor group whose basket is fully eligible.
