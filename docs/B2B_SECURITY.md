# Institutional security

The API uses verified Supabase sessions, validated organization membership and transaction-level tenant and resource checks. The API database role executes approved RPCs. Raw institutional tables, private supplier data, allocation writes and owner-level settlement activity are outside direct PostgREST access. The worker has explicit expiry functions.

Scoped permissions cover institution owners, department managers, procurement managers, finance managers, approvers, auditors and future inspection and receiving roles. Financial limits and separation of duties are checked at decision time. System journal events record the exact version and operation. Institution verification and supplier status are checked before new procurement commitments.

RFQ suppliers receive delivery PIN and city, aggregate sizes and quote terms. Full commercial delivery and billing information is confined to authorized users on an issued order. Clarifications are private to the buyer and the selected supplier. Individual measurements and student records have no enabled collection or disclosure path. Bulk import rejects unexpected fields and formula-leading size labels. Managed Storage, document retention and live organization security still require deployment verification.
