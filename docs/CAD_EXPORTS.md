# CAD document exports

Supported evaluation formats include full-size PDF, A4 tiled PDF, A3 tiled PDF, configured plotter PDF and SVG. Every file uses a validated immutable revision, vector sewing paths, polygon cut lines, piece names and cut counts, marks, grain and folds where present. Files include a prominent evaluation watermark and 100 mm calibration square. No PDF or SVG endpoint enables production cutting.

PDF converts directly using `mm * 72 / 25.4`. The tile transform translates the same world origin for every clipped window. Tile labels and crosses identify adjacent sheets. A cover documents printing at Actual size or 100%, measuring both axes and assembling deliberate overlap. A default A4 export of the fixture has one calibration page and two vector tiles. The full-size version has one calibration page and one geometry sheet. Plotter PDF accepts bounded custom physical sheet dimensions and uses the same clipping and overlap rules when multiple sheets are needed. The checked 610 × 914 mm fixture has a calibration cover and one geometry sheet.

SVG uses explicit millimeter dimensions, a matching viewBox, separate layers and native Bézier paths. All markup is generated from trusted numeric geometry with escaped text and no remote resources. The API has no SVG import path.

Jobs are idempotent and produce private objects under `cad-exports/evaluation/`. The API rechecks the workspace before issuing a 60-second signed attachment URL. The renderer allows up to 64 PDF pages and 4 MiB per document. A tiled overlap setting from 5 to 25 mm and a margin from 8 to 20 mm are available at the API boundary.

The export preview returns the physical sheet size, page count and tile grid before queuing. The renderer uses the same plan for the resulting file.

DXF can use the same revision and vector adapter boundary. AAMA/ASTM conventions, reference files and representative third-party imports are needed before exposing a DXF option. Physical printer accuracy and vector imports into external desktop CAD remain unverified.
