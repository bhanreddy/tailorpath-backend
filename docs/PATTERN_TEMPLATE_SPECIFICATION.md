# Pattern template specification

A schema version 1 definition contains the template ID and version, category, method, source, fabric assumptions, review level, measurements, parameters, formulas, pieces, matching seams and optional constraints. IDs are stable ASCII identifiers. The database governance schema requires an experimental garment definition and independently documented numeric cases.

- Measurement fields carry meaning and physical bounds. Design, wearing ease, design ease, seam allowance, hem allowance and shrinkage are explicit parameter categories. Negative ease needs a documented stretch threshold and fit method. A garment author must validate the actual fabric before production usage.
- A published definition may bind Studio measurements through a reviewed mapping of garment type, measurement template ID and version, and distinct source fields. See [Studio CAD integration](CAD_INTEGRATION_CONTRACT.md).
- Geometry points are pairs of formula references. An ordered piece edge specifies a semantic role, endpoint and optional quadratic or cubic controls. The final edge closes at the declared start. Grainline endpoints, fold edge, marking locations, material, cut count and mirror behavior are declared on the piece.
- Seam relationships identify the two assembly edges, signed intentional difference and tolerance. Template constraints select a numeric check and the message to show on failure.
- The compiled template accepts up to 24 pieces, 256 edges total and 64 seam relationships. Individual contours enforce additional geometric limits at runtime.

Reference Panels v1 uses a curved and a straight piece, one 200 mm seam join, and independent allowances. The blouse requirements contract lists five proposed measurement concepts and the drafting evidence required for implementation. A new drafting school requires its own sourced template family and fixtures.
