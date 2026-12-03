# Video upload pipeline

Save a draft, choose or record a file, then create an upload session with its size, declared content type and sampled fingerprint. The app accepts MP4, MOV and WebM. The default ceilings are 100 MiB and 90 seconds. Deployments can adjust them within the schema bounds. Each creator can open up to three concurrent reservations and twelve per rolling day.

PostgreSQL reserves an idempotency key before the provider call. A lost response leaves an observable provisioning reservation. Retry the same request or cancel the reservation and start a new one. The app reads the provider offset before sending video and after an ambiguous chunk response. It uses 5 MiB chunks plus the final remainder. Reselecting the same file recovers the session across screen visits while the URL remains valid. [Cloudflare TUS constraints](https://developers.cloudflare.com/stream/uploading-videos/resumable-uploads/)

A signed event queues reconciliation. The worker confirms provider state, signed-only delivery, declared byte count, duration and dimensions before writing the managed asset. Expiry checks the provider before marking an abandoned upload. A processing deadline checks provider state again after 24 hours and queues cleanup when a processed result has still failed to arrive. Provider execution remains subject to worker availability.
