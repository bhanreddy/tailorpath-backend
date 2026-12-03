# Fabric marker planning

Marker planning expands each piece into its required instances for one material. It orients and optionally mirrors the saved cut contour, then searches ordered candidates derived from fabric and existing piece boundaries. Bounds reject distant candidates early. Exact segment distance on the flattened cut polygon enforces spacing. A second layout pass checks material, multiplicity, grain, direction, fold, margins, optional rectangular defects and all pairwise clearances.

The first pass sorts by cut area. Improve mode compares it with height order and one seeded order. Stable IDs break ties. The planner accepts up to 40 instances, 12 defects and 6,000 candidates. The worker imposes a two-second computation deadline between checks. A cancelled job cannot publish a result. Work already executing reaches the next controlled boundary.

For each valid marker, utilization equals placed polygon area divided by usable fabric width times required length. Required length includes the two end margins. A folded marker uses one modeled lay surface and its cut-on-fold edge position. Invalid layouts report issues and unplaced pieces.

Default fixture at 320 mm gross width with 10 mm selvage per edge uses 240 mm of length and 88.92% of its modeled marker area. At 200 mm it uses 475 mm and 74.88%. At 110 mm both pieces are unplaced. These figures describe model geometry and do not enter Studio stock movements.

Manual coordinate and permitted orientation edits are independently revalidated. Locked placements carry into a new job. Expo exposes material, open or folded lay, margins, spacing and grain settings. The API also accepts rectangular defects. After a worker finishes, an authorized operator can independently validate placements and save an immutable marker revision. Parent checks prevent concurrent edits from replacing saved history. For example, moving both reference panels down 15 mm increases the estimate from 240 mm to 255 mm in a new revision. The 240 mm result remains reopenable.

Studio displays a linked garment’s current per-marker estimate. Shrinkage, cost accounting and stock allocations remain separate work.
