# Commerce security

The API validates signed identity, a current session and object ownership. Vendor actions resolve the active approved organization and capability in PostgreSQL and keep buyer details scoped to assigned fulfillment. Finance approval is a separate platform permission. The database removes browser roles' direct access to payment tables and protected procedures.

Revalidate provider callbacks and HMAC-signed webhooks. Use the database outcomes and amount comparisons for fulfillment, refunds and payable recognition. Signed downloads use persisted private paths and expire after 60 seconds. Keep gateway keys, carrier accounts and Storage service credentials server-side. Keep logs free of full addresses, signatures and complete event bodies.

Local verification covers direct authenticated access denial, cross-buyer and cross-vendor access, stale writes, tampered webhook bytes, duplicate capture and approved refund replays. Production authorization also needs managed Supabase tests with actual API/worker roles, live storage policies and provider sandbox credentials.
