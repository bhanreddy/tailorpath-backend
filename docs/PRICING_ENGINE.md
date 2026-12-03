# Pricing engine

The server stores INR prices as integer paise and returns them as decimal strings. PostgreSQL uses exact `numeric` quantities. Declared MRP must be at or above the offer price. The marketplace shows it after an operator checks the printed price. A changed declaration requires a fresh check.

Each offer defines a minimum, optional maximum, increment, selling unit and inventory conversion. Allowed quantities satisfy `(quantity - minimum) mod increment = 0`. Each wholesale threshold starts an open-ended step ending at the next threshold, or at the offer maximum. Thresholds strictly increase and align with the quantity increment. Unit prices are positive and never increase across successive tiers.

- An offer at ₹100 per pack with tier starts at 10 packs for ₹90 and 50 for ₹80 yields ₹900 at 10 packs and ₹4,000 at 50 packs.
- An offer at ₹185 per meter with a 0.50 m minimum and a 0.25 m increment yields ₹231.25 at 1.25 m. The server rejects 1.10 m.

`GET /api/v1/offers/{id}/quote?quantity=1.25` resolves the current offer, applies its highest eligible tier and returns unit price, line subtotal, exact inventory quantity and whether one eligible location can cover it. The engine rounds the line subtotal once to a whole paise. For example, half a meter priced at 10,001 paise per meter produces 5,001 paise. No shipping, payment, checkout tax calculation or stock reservation is performed by a quote.

For future checkout, use the offer ID and quoted quantity as input. Recheck seller, price, product publication and exact unit conversion in the allocation transaction. Persist a price and tax snapshot on the eventual order.
