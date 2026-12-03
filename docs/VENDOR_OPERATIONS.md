# Vendor operations

1. Choose a verified vendor workspace from the account switcher.
2. Search the published catalog by product name, brand or model. Select an existing variant to create an offer, or propose a product when the canonical listing is missing.
3. Save a proposal draft, add only the variants actually sold and upload any product photographs. Review feedback and resubmit from the saved proposal.
4. Set seller SKU, selling unit, minimum, increment, retail price, declared MRP, optional wholesale tiers and fulfillment terms. Activate the offer after the catalog product is published.
5. Create a warehouse or store location. Enter opening stock from the SKU list. Use receipts, damage, recount or transfer operations for later changes.

Seller permissions `marketplace.catalog`, `marketplace.offers`, and `marketplace.inventory` use the existing membership and override model. The approved seller organization supplied by the authenticated workspace controls every mutation. Seller ownership and authorization are checked again in the database for sensitive functions.

## CSV offer import

Download the protected template. Use the published product slug and active variant UUID. CSV imports create draft offers and support up to 100 rows. The preview checks quoting, headers, identifiers, duplicate price channels, price and unit rules. A queued job revalidates and applies the batch in a single transaction. If one row fails, no offers from the batch remain. The downloadable template contains static column headers.

Examples of valid inputs include a fabric offer with selling unit `meter`, minimum `0.50` and step `0.25`, and a needle offer with selling unit `pack` and pack size `10`. For worker operations use the existing `pnpm worker:start` process. For cleanup use `pnpm marketplace:maintenance` on the scheduled maintenance runner.
