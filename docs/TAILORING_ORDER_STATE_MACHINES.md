# Studio order and garment state machines

A draft contains one to 40 garment lines, a customer, priority and delivery target. The server captures the price list, quantity, discount, additions and configured inclusive tax allocation. An optional quotation is versioned. The latest issued quotation must be recorded as accepted before the order is confirmed. Confirmation moves each line to confirmed or measurement pending, depending on its workflow and available measurement.

Standard garments progress through cutting, stitching, optional embroidery, trial, possible alteration and quality check before becoming ready or delivered. A no-trial workflow can go from stitching or embroidery to quality check. An alteration order starts at alteration. Managers can hold, resume or cancel supported stages with a recorded reason. Delivery or cancellation requires resolved material allocations. Cancellation also requires reconciliation of active payments.

A garment carries its own optimistic version. The order derives its status from all garments, including partially ready and partially delivered. Version conflicts and inadmissible transitions return HTTP 409. Historical quotes, order status events, production updates and price snapshots remain available according to permission.
