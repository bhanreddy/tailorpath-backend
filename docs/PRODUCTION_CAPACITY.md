# Institutional production capacity

**Current status · planned.** Production location, capacity evidence, calendar reservations and their authorization require implementation. The purchase order exposes supplier, due dates and an immutable quantity allocation as inputs. [Purchase orders](PURCHASE_ORDER_ARCHITECTURE.md)

Track declared capacity apart from independent verification and use bottleneck work centers, booked shifts and documented downtime for actual scheduling. When a supplier accepts an order, a capacity reservation must be transactional across overlapping allocations, version-specific and reversible through an authorized change.

If two orders compete for one remaining cutting shift, the second allocation must get a conflict or propose a different shift. If equipment maintenance reduces available time, flag impacted commitments while preserving their history.
