# Hyperlocal architecture

Phase 08 uses the existing Express API, PostgreSQL database, Expo app and workers. Store pickup and local delivery use Phase 04 checkout, orders, payments, reservations, refunds and shipment records. Tailoring requests are converted into Phase 06 Studio orders. Phase 07 cutting governance still controls production CAD.

```mermaid
flowchart LR
  Expo[Expo discovery and workspaces] --> API[Express API]
  API --> Geo[Public geography and branch projections]
  API --> Commerce[Checkout, payments and fulfillment]
  API --> Tailoring[Requests, quotations and bookings]
  Geo --> DB[(Supabase PostgreSQL)]
  Commerce --> DB
  Tailoring --> Studio[Studio CRM, calendar and production]
  Studio --> DB
  DB --> Worker[Existing checkout and notification workers]
```

- [Geography and provider requirements](GEOLOCATION_ENGINE.md)
- [Branches, public stock and opening hours](LOCAL_STORE_MANAGEMENT.md)
- [Collection](CLICK_AND_COLLECT.md) and [Local delivery](LOCAL_DELIVERY.md)
- [Tailor discovery and moderation](TAILOR_MARKETPLACE.md)
- [Requests and quotations](CUSTOM_TAILORING_WORKFLOWS.md)
- [Studio order conversion](STUDIO_MARKETPLACE_INTEGRATION.md)
- [Consent and measurements](MEASUREMENT_SHARING.md)
- [Fabric and garment logistics](GARMENT_LOGISTICS.md)
- [Phase 08 implementation report](PHASE_08_IMPLEMENTATION_REPORT.md)
