# Inventory reservations

Confirmation locks the buyer's checkout and cart and freezes offer data. It selects seller locations able to fulfill all their lines, then locks inventory in location and ID order. A conditional update requires sellable quantity at the time of reservation. A failed update rolls back the whole checkout, including coupon and payment-intent work. Fractional units are preserved precisely.

Expiry and capture share the checkout lock. Expiry releases every active balance used by that checkout. Once confirmed, the hold stays active until dispatch commits the physical deduction or an eligible cancellation releases it. Replacement dispatch makes a distinct available-stock deduction at the original location. The legacy inventory sweep skips new commerce holds.

The PostgreSQL acceptance script runs the last-item case and the expiry/capture race across independent connections. SQL fixtures are isolated in a disposable database.
