# Seam allowance engine

The output keeps sewing curves and a separate cut polygon. The engine flattens each edge at 0.02 mm and repeats its assigned allowance across the corresponding chords. It offsets each chord perpendicular to the sewing contour and intersects adjacent support lines. The miter cap defaults to four times the larger local allowance. A bevel joins corners outside that bound.

A regular, zero, hem or edge-specific allowance is declared by the template. Straight fold edges use zero allowance. For example, 10 mm top and 20 mm hem offsets extend a 200 mm panel to 230 mm. A 5 mm side and zero opposite allowance extend a 100 mm panel to 105 mm.

The cut polygon rounds to 0.001 mm and is checked for winding, collapse, crossing edges and sewing vertices remaining within a 0.001 mm validation tolerance. Tight concave channels can be rejected when offsets intersect. The derived cut polygon is an approximation. General Boolean repair, offset arcs, seam-fold compensation at darts and exact curved joins require further verification. Blocking failures prevent evaluation exports and marker jobs.
