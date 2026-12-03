# Service pricing

Price rules match service, category, owned address city or PIN prefix, machine type and effective interval. Lower numeric priority wins, followed by specificity, latest effective start and rule ID. The existing ₹50 inspection default is a data record. Configure different policies for an inspection, fixed service or explicitly no-charge visit.

Authoritative quote discovery returns a digest of the matched pricing and service policy. Confirmation compares the current digest before committing an appointment, payment and commercial snapshot. Client inputs never set the booking or approved quote amount.

Use exact paise strings across API boundaries. The repair quote is itemized labour, consumables and approved stockable spare parts. The backend calculates products of unit price and quantity, configured discount, applied inspection or fixed-service credit, and applicable tax included in the total. The business must approve local rates, the tax basis and cancellation economics before enabling customer charges. Current late cancellations use assisted review. No automated cancellation fee is charged.
