# Media security

The API verifies authentication for drafts, upload authorization, community writes and owner preview. Browser-origin upload credentials are scoped to one asset and returned with no-store headers. Previously public legacy buckets are private and direct database media grants are revoked for anonymous and authenticated Data API roles.

Stream webhooks require a constant-time HMAC comparison over the timestamp and original bytes. The API accepts a five-minute clock window and deduplicates payload hashes. The worker reads the authoritative provider status before changing media state. Shared feed eligibility gates playback, adjacent discovery and social data.

Keep media secrets, signed URLs and raw provider responses out of logs. Use a dedicated API connection role and limited worker grants. Validate passwordless guest access, signed URL expiry, worker networking and provider deletion on staging. Delete workflows preserve review and transaction history subject to agreed retention. See [media provider requirements](MEDIA_PROVIDER_INTEGRATION.md).
