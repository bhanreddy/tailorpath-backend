# Commerce architecture

One customer checkout produces one parent order, one vendor order per seller, and immutable order-line snapshots. Each vendor order uses a location that can fulfill its complete selected basket. Catalog offers, quantity validation, SKU stock, identity and seller workspaces reuse Phase 03.

PostgreSQL owns commercial decisions and state transitions. Express validates and authorizes commands and exposes bounded projections. The worker owns provider I/O, expiry, reconciliation and PDF publication. The Expo app displays server totals and treats payment callbacks as a prompt to verify server state.

The public capabilities endpoint reports configured checkout modes. The three commerce activation switches default to false. Address ownership, SKU supply and configured PIN tariffs are checked when quoting and committing. Existing app routes for catalog, identity and workspaces remain the entry points.

Schema changes are migrations 0017–0024. Apply them through the repository's migration workflow and deploy API and worker together. Regenerate `schema.sql` and OpenAPI after changes. The host-specific setup and sign-off are tracked in the [implementation report](PHASE_04_IMPLEMENTATION_REPORT.md).
