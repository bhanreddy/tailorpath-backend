# CAD coordinate system

Every piece has a template-defined local origin. Positive X points right and positive Y points down. Millimeters are canonical. Angle values use radians internally with positive rotation visually clockwise. Marker orientation enters the public contract as 0°, 90°, 180° and 270°.

A point transform uses `(ax + cy + tx, bx + dy + ty)`. Composition applies the inner matrix first. For example, rotating 90° then translating 10 mm along X sends (4, 0) to (10, 4). A marker mirror reflects X before its rotation, then shifts the resulting bounding origin into the fabric position.

Generated construction points and overrides round to 0.001 mm, with half ties away from zero. Geometry calculations use binary floating point. The distance predicate tolerance is 0.0000001 mm, the normalized angular threshold is 0.000000000001 and the world coordinate limit is ±300,000 mm. Review [curve tolerances](GEOMETRY_ENGINE.md) for operation-specific accuracy.

Viewport offsets and zoom act after physical piece and scene layout. A physical length of 100 mm can appear at 100 screen points at scale one or 200 at scale two. Both represent the same diagram segment. Exports use physical transforms only. PDF converts millimeters to points at 72/25.4. SVG uses millimeter attributes and matching viewBox extents.
