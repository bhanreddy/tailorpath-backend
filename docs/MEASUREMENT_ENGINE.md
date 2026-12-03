# Measurement engine

System templates cover blouse, kurti, shirt, trouser, salwar, lehenga, dress, uniform, alteration and saree edging. Studios can add garment-specific templates with required fields and ranges. Template revision creates a separate row. The server validates both the garment applicability and every typed field against the selected schema.

A measurement revision retains its exact entered string, entered unit, canonical decimal microns, date, notes and a template snapshot. PostgreSQL performs the conversion. For example, `34 1/64 in` becomes `863996.875` microns and `87 cm` becomes `870000`. Inch fractions accept denominators 2, 4, 8, 16, 32 and 64. Supported decimal units are millimetres, centimetres and inches.

A new measurement uses the next version number under a lock. Existing order garments refer to the specific revision and retain a copy. Fit changes add another revision. Legacy measurements without a captured template snapshot require a fresh structured revision before use on a new order.
