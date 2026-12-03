# Measurement sharing

A customer can share selected fields of a matching system garment template after a confirmed booking. The grant is scoped to an individual garment and its accepted Studio. Only staff with Studio measurement permission can read that grant. Field names, numeric values and ranges are checked using the existing measurement engine. Each share or revocation updates the grant revision and writes an audit action without recording values.

Eligible production staff accept a complete grant through the existing Studio measurement and garment commands. This writes an immutable measurement revision and freezes it to the garment in the same transaction. Revocation removes the live field values and denies future reads of that grant. A snapshot already recorded for production remains part of the original order.

Appointments scheduled by authorized Studio staff use the existing calendar transaction and overlap check. The customer sees linked appointment status and receives in-app notification. Customer self-booking, travel buffers, multiple staff calendars, and selecting an existing customer-wide measurement profile remain open. [Studio measurement engine](MEASUREMENT_ENGINE.md), [CAD handoff](CAD_INTEGRATION_CONTRACT.md).
