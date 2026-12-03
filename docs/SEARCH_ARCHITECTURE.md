# Search and discovery

PostgreSQL maintains a weighted search document for each canonical product. Title and model rank highest. Brand and category follow, then descriptive and searchable attribute text. Normalized names, brands and models also use trigram indexes. A visible exact model match narrows the search to that model. Common terms use full-text matching, token-prefix queries and trigram similarity. Curated exact phrases expand before matching. For example, “silai machine” expands to “sewing machine” and “blouse lining” expands to “lining.”

The initial configuration uses the language-neutral PostgreSQL `simple` dictionary. Curated transliterated aliases support the documented phrases. Additional languages need representative test corpora and a locale-aware normalization policy before rollout.

## Ranking and filters

- Exact model candidates use the model index. Other matches rank by exact name, brand or category, followed by full-text, prefix and trigram relevance. In-stock availability adjusts ties within relevance bands.
- Offers rank by in-stock status, then unit price, seller-entered dispatch preparation and offer UUID. Prices and dispatch are shown with their unit and terms. Geographic serviceability is separate from offer ranking.
- Newest, price and genuine customer rating use deterministic UUID tie-breakers. Customer ratings come from published reviews tied to delivered orders and the matching product variant. The UI exposes rating controls when real rating data exists.
- Product, category, brand and all selected attribute predicates must apply to the same candidate. Multiple selected values within an attribute are alternatives. Variant filters and seller, price, unit and stock criteria must be satisfiable on the same offer.
- Catalog search cursors bind to the query, applied filters and sort. During concurrent catalog or price changes, refreshing begins a new traversal.

Suggestions make a bounded query, separate from facets. The app debounces suggestions and cancels obsolete requests. Facet counts are fetched when the user opens filters or sorting. General browsing uses a first-page path that reads prices only for the requested cards. Related products and configured collections provide deterministic discovery without popularity estimates.

Search analytics records normalized query, result count, selected product and filter kinds without a user ID, session ID or IP address. The API skips email-like and phone-like queries. The maintenance command prunes events after 30 days.
