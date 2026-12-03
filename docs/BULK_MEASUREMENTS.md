# Bulk size distribution

Standard-size requisition lines carry aggregate counts per label and delivery location. A typed quantity or imported map must total that line’s approved whole-piece quantity. Awards consume the corresponding size counts. Purchase orders preserve the allocation and delivery address from the accepted version.

The aggregate CSV template accepts `line_number,size,quantity` only. A preview checks duplicates, valid size labels, line scope and exact totals. An idempotent apply command creates a new requisition revision. The importer accepts up to 3,000 rows and 30 sizes per line. The raw upload stays in the request body. It is neither stored nor exposed to suppliers. Invalid input returns bounded row-level details.

Example. The rows `1,M,700` and `1,L,500` can replace the proposed distribution for a 1,200-piece line during drafting. A repeated size or a 1,199-piece aggregate is rejected.

XLSX, validated size-chart measurements, individual garment fittings, CAD grading, and identifiable adult or student data collection are separate outstanding capabilities. Child data collection requires approved governance and consent processes before activation.
