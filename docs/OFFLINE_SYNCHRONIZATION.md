# Studio offline drafts and synchronization

A basic draft stores the signed-in user and selected workspace scope, one operation UUID, customer UUID, garment type and optional measurement revision UUIDs, selected workflow, quantities, priority and due time. Native builds use SQLite. Web uses localStorage. Local storage contains no contact names, addresses, payment information, measured values or instructions. Custom notes, design and price changes require the connected composer.

A local draft is explicitly saved and then explicitly submitted. Restart recovery can show the limited local draft for the last selected Studio while the API is unavailable. A new backend order requires active authorization and revalidation of every linked record. Exact retries reuse the operation UUID and body. Confirmed success clears the queue item. Switching workspaces isolates query keys and draft lookup. Sign-out removes local draft data.

One basic pending draft per user and business is supported. The initial choices need previously loaded references. Automatic synchronization, multiple pending drafts, an offline directory and conflict editing are pending. The web asset shell must already be usable for browser recovery.
