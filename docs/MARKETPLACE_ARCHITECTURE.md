# Marketplace architecture

The Expo marketplace, vendor workspace and administration console share the same Express API and Supabase project. Supabase Auth establishes identity. The existing organization membership and permission functions authorize seller actions. PostgreSQL owns catalog visibility, offer pricing and inventory mutations. Supabase Storage holds catalog photographs in a private bucket.

```mermaid
flowchart LR
  Expo[Expo customer, vendor and admin screens] --> API[Express API v1]
  API --> Identity[Phase 02 identity and workspace checks]
  API --> Catalog[(PostgreSQL catalog and inventory)]
  API --> Storage[Private Supabase Storage]
  Worker[Existing job worker] --> Catalog
  Maintenance[Marketplace maintenance command] --> Catalog
  Maintenance --> Storage
```

A product can have several variants. Multiple sellers can offer the same variant. Each offer has its own price, selling unit and terms. Offers from one seller that use the same SKU draw from the same location balances. Marketplace discovery sees eligible offers and availability. It has no access to customer identities or warehouse locations in its response.

Migrations `0012` through `0016` extend the existing commerce schema. They preserve product, offer and inventory identifiers and keep the Phase 02 guest routes working. Approval of a vendor or local-store application provisions the marketplace seller in the same transaction. Organization or seller suspension immediately removes affected offers from fresh reads.

The existing worker processes bounded CSV imports. The marketplace maintenance command prunes abandoned media and search events. Pricing reads can support a future checkout service, which will need to revalidate the offer and allocate stock in a transaction.

[Catalog model](CATALOG_DESIGN.md) · [Pricing](PRICING_ENGINE.md) · [Inventory](INVENTORY_ARCHITECTURE.md) · [Search](SEARCH_ARCHITECTURE.md) · [API](API_CONTRACTS.md)
