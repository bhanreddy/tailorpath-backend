# Studio customer management

An authorized member can create, search, edit and archive a customer inside the selected business. Customer creation does not create an authentication account. Phone numbers use E.164. The database enforces one phone number per business, including archived records. Edits and archival require the customer version returned by the API. Callers can reuse a command key for exact retry after a lost response.

Customer data remains private. Production staff see the fitting data pinned to their assigned garments. Finance projections expose only the data required by their own document and payment operations. Archival removes a customer from intake and search while preserving relationships to older records. The activity projection includes up to 25 recent orders and 25 appointments when the role allows the relevant domain.

Alternative contacts, consented photos, communication logs, deduplication previews and merge, and customer exports are pending.
