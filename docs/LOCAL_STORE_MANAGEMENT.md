# Local store management

An approved local-store organization can publish more than one branch. Each branch has a public storefront, opening hours, timezone, holiday overrides and mapped stock locations under the existing vendor account. Platform catalog operators create and publish branches. Authorized inventory staff update their own branch schedules through the vendor workspace.

A branch catalog joins its mapped, active inventory locations with approved offers and sellable quantity. Prices come from the branch offers. A product stocked only at another branch stays out of the branch catalog. Transfers and adjustments still use the existing inventory commands and write the same inventory movement history. [Inventory architecture](INVENTORY_ARCHITECTURE.md).

The store detail shows actual supplied public photos, address, contact actions, configured hours, a public link and eligible fulfillment choices. Missing photos and hours receive explicit fallback states. Overnight hours use the previous operating day's slot. A holiday override governs the entire local date. Customer-facing product detail opened from a storefront limits seller offers to the relevant branch.

Product reviews still use the product review workflow. Store-specific review submission, branded policies and storefront QR generation remain open.
