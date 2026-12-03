# Video platform architecture

TailorPath authorizes publishing, records media and review state, and serves metadata through the existing Express API. PostgreSQL owns creator eligibility, audience rules, audit history, engagement and commerce references. Cloudflare Stream is the media adapter. Upload bytes travel directly from the client to Stream and playback bytes travel directly from the CDN to the player.

Media readiness and publication are independent. Only a provider-confirmed managed asset can enter review. A permitted moderator publishes eligible content. The API evaluates current creator eligibility, verification, audience, blocks and removal before listing or signing playback.

Migration 0055 establishes media and publication. Migration 0056 adds community and search. Migration 0057 adds viewing history, reporting, product and business links, and attribution. The legacy tutorials route returns metadata without direct delivery credentials. Legacy media requires migration through the managed ingest flow to appear in Learn.

Stage boundaries and verification evidence are in [the Phase 09 report](PHASE_09_IMPLEMENTATION_REPORT.md).
