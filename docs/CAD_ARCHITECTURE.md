# Cutting CAD architecture

Cutting CAD 0.7.0 provides a physical-unit evaluation workflow built around two analytic reference panels. The backend owns template compilation, canonical geometry, save-time validation, revision storage and document generation. Expo uses the same engine for immediate previews.

- `src/modules/cad/engine` is portable strict TypeScript. It uses decimal measurement normalization, a bounded formula DAG, typed vector geometry, template topology, semantic validation, point grading and marker planning.
- `projects.ts` and migration 0042 implement authenticated, scoped revision commands. Each saved revision has a frozen measurement snapshot, resolved parameters, original vector geometry, validation issues and a content checksum.
- `processing.ts` and migration 0043 send marker and export work to the existing durable queue. The worker runs against the saved revision and writes its result independently of the HTTP request.
- `governance.ts` and migration 0044 store immutable definitions, independent numeric fixtures and audited evaluation publication decisions.
- Migration 0045 connects published definitions and pinned Studio sources to the project lifecycle. Migration 0046 stores validated marker revisions and exposes garment planning estimates.
- Expo consumes generated JavaScript and declarations in `frontend/src/features/cad/engine-generated`. Native Skia and Web SVG consume vector display paths derived from canonical millimeters.

From `backend/`, run `pnpm cad:sync` after editing the authoritative source and `pnpm cad:check` in a checkout containing both projects. The check recompiles and compares every artifact byte, the version and SHA-256 manifest. Frontend `pnpm typecheck` independently checks the artifact manifest. Bump the engine version for a released geometry or serialization contract change. A revision always reopens from its saved document.

The existing centimeter preview API remains available for compatibility and reports experimental status. The new workspace uses the authored reference fixture. Hosted rollout requires migrations, the established API and worker roles, and the private `cad-exports` bucket.

## Apparel CAD benchmarks

CLO documents separate sewing outlines and seam allowances plus explicit DXF-AAMA and DXF-ASTM export variants. TailorPath currently implements separate vector and cut layers and PDF/SVG evaluation files. Apparel interchange needs target import tests. [CLO seam allowance](https://support.clo3d.com/hc/en-us/articles/115015714428-2D-Seam-Allowance), [CLO DXF options](https://support.clo3d.com/hc/en-us/articles/115000493067-2D-Pattern-DXF-Import-Export).

Optitex describes material-specific markers, manual placement, defects and constrained automatic nesting. TailorPath provides a bounded single-material contour planner with independent validation. [Optitex Marker](https://optitex.com/products/marker/).

Gerber AccuMark covers pattern design, grading and marker making. Lectra Modaris covers reusable base blocks, style lines and industrial grading. TailorPath has an explicit point-grade evaluator and evaluation governance. Independent block, grading and field validation remain prerequisites for apparel use. [Gerber AccuMark documentation](https://gerber-help.lectra.com/AccuPlan/Recommended_Configuration.htm), [Lectra Modaris](https://www.lectra.com/en/fashion/products/modaris).
