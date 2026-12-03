# TailorPath Phase 07 implementation report

**Phase 08 readiness · NOT READY.** The reference workflow runs from parametric preview through immutable revision storage, contour placement and true-scale evaluation export. Qualified garment review, full apparel workflows and production release verification remain open.

## Repository audit and prior phases

The two Git repositories already contained identity and permission infrastructure, marketplace inventory, commerce, service jobs and the Studio ERP. The legacy CAD prototype used two manually maintained formula implementations, rounded centimeter paths, a rectangular fabric estimator and a simulated export action. Its seed labeled three garment families verified with untraceable reviewer labels. Phase 07 switches those legacy records and API responses to experimental and removes the duplicate frontend formulas.

- Phase 02 supplies authenticated sessions, verified organization selection, roles and permissions.
- Phase 03 supplies catalog and stock records. Phase 04 supplies idempotency, commerce and private document patterns. Phase 05 supplies additional durable job and private-document examples.
- Phase 06 supplies Studio's immutable measurement revisions and frozen garment handoff, authorized order and design data, custody and material stock movements. Earlier reports documented managed hosting, billing, provider and production acceptance gaps. The local regression suite exercises the existing modules against the expanded schema. [Phase 06 report](PHASE_06_IMPLEMENTATION_REPORT.md).

## Architecture and numerical precision

The pure TypeScript engine owns millimeter primitives, line and curve math, contour validation, simple clipping, offsets, exact measurement conversion, the restricted expression graph, semantic pattern generation, point grading and marker planning. A generated Metro build uses the same source and a checked SHA-256 manifest. Formulas are JSON, evaluated in dependency order with bounded syntax, allowed operators and incremental value caching.

Coordinates use 0.001 mm quantization. Default curve approximation error is 0.02 mm. Original decimal and fractional input survives normalization, including `34 1/64 in → 863996.875 μm`. Canonical sewing geometry retains Bézier control points. [Architecture and CAD benchmark](CAD_ARCHITECTURE.md), [coordinate system](COORDINATE_SYSTEM.md), [geometry engine](GEOMETRY_ENGINE.md), [formula engine](FORMULA_ENGINE.md).

## Template and reference verification

Reference Panels v1 computes a 200 mm matched seam on each piece and a 140 × 230 mm straight cut outline. Tests check mixed units, deterministic output, incremental regeneration, a crossing override, independent allowances and intentional seam-difference checks. A point-grading fixture widens one panel by 20 mm while keeping its assembly seam 200 mm.

The fitted blouse has a measurement and evidence contract. The NIMI training exercise is a documented candidate. Implementing its body-to-block geometry requires licensed drafting rules with precise landmarks, independent measurement-to-pattern cases, fabric and ease rules, and pattern-maker fitting review. The legacy princess blouse, kurti, sleeve and shirt previews are evaluation artifacts with incomplete independent evidence. [Template contract](PATTERN_TEMPLATE_SPECIFICATION.md), [garment validation](GARMENT_VALIDATION.md), [grading](PATTERN_GRADING.md).

## Pattern editing and revisions

The workspace supports parameter commits, control-point coordinates and dragging, optional 1 mm snapping, 32-step undo and redo, viewport controls, piece selection, two-point measurement, edge-length inspection, and cut and grid toggles. Selected revisions re-open from canonical vectors. Recoverable native reference drafts use SecureStore where available and stable retry keys. The referenced order measurements are read-only. [Workspace UX](../../frontend/docs/CAD_WORKSPACE_UX.md), [interaction system](../../frontend/docs/CAD_INTERACTION_SYSTEM.md).

Migration 0042 extends existing projects and revision records. Parent checks and row locks let one concurrent save win. PostgreSQL 18.3 with two independent connections confirmed one committed save, one stale-parent conflict and the original checksum preserved. A SHA-256 checksum covers the immutable content at rest. Migration 0043 adds reference-bound marker results and uses the existing export and job records. Migration 0044 adds template authoring and review fields, state transitions and immutable formula content. Migration 0045 makes published versions usable in projects, including explicit same-family upgrades and confirmed Studio sources. Migration 0046 saves independently validated marker revisions and enables custom plotter PDF outputs. Two independent PostgreSQL connections also confirmed one marker save and one stale-parent rejection. The consolidated schema is generated from the ordered migrations.

## Seam allowances and assembly validation

Offsets use per-edge outward displacement, miter and bevel joins, and a post-offset contour check. Assembly compares curve lengths with documented design difference and tolerance. Curved cut lines are polygon approximations, with separate canonical sewing curves. Difficult concave joins can fail validation. Dart marking is supported in the model. Dart closure and production matching allowance rules still need evidence. [Seam allowance engine](SEAM_ALLOWANCE_ENGINE.md).

## Marker algorithm and measured results

The deterministic bounded search uses actual cut contours, not rectangle area, after broad-phase bounds. Validation rechecks fabric boundaries, orientation, spacing, material, fold and quantities. The workspace configures material, open or folded fabric, margins and grain. It allows typed moves, rotation, locks, reset, and saving or reopening validated marker revisions. Rectangular defects are configurable through the API. Supported estimates stay separate from inventory accounting.

A local Node run measured 200 warm iterations after 20 warmups for each condition using the analytic reference pair. Seed 42 and default 10 mm selvages, 5 mm piece spacing and 5 mm end margins were used.

- **320 mm fabric.** 240 mm required length, 88.92% utilization. Initial p50 0.86 ms and p95 0.93 ms. Improve p50 1.40 ms and p95 1.50 ms. The resulting length was identical.
- **200 mm fabric.** 475 mm required length, 74.88% utilization. Initial p50 0.82 ms and p95 0.87 ms. Improve p50 1.40 ms and p95 1.51 ms. The resulting length was identical.
- **110 mm fabric.** Both pieces unplaced. Initial p95 0.86 ms and improve p95 1.42 ms.

These fixture tests establish local behavior. Larger real marker benchmarks and a measured hand-marking baseline remain open. [Fabric nesting](FABRIC_NESTING.md), [benchmark script](../scripts/verify-cad-artifacts.ts).

## Export dimensional verification

PDFKit produced vector full-size, A4, A3 and custom plotter documents and the SVG renderer emitted explicit millimeter dimensions. The worker published only evaluation files from valid saved revisions. Poppler identified A4 at 595.276 × 841.890 points. Independent pypdf inspection measured the calibration rectangle at 100.00000002 mm on both axes in the full-size, A4, A3 and 610 × 914 mm plotter PDFs. An XML parser confirmed a 325 × 407 mm SVG with matching viewBox and a 100 × 100 mm calibration rectangle. Tile streams use the same 1:1 physical transform and clip windows. [Export contract](CAD_EXPORTS.md).

**Physical printing verification.** Printer measurements for X and Y remain open. Apparel DXF compatibility, physical plotter verification, physical tile assembly and desktop vector-application import verification also remain open.

## Tailor Studio integration

The garment detail routes to CAD using the Phase 06 handoff. It reads the immutable order measurement and checks the original value against the stored exact conversion. Personal and Studio projects are supported. Reference dimensions are entered independently. A published evaluation template with a matching garment type and measurement template version can generate order-linked geometry. The link stores the original mapped readings and reading provenance. Studio exposes saved per-marker estimates by material. Selecting a standalone customer measurement revision directly in CAD remains open. [Studio CAD integration](CAD_INTEGRATION_CONTRACT.md).

## API and screens

- `/cad/reference-template`, `/cad/generate`, `/cad/validate` and the authenticated `/cad/template-library` expose reference metadata, validation and the evaluation library. Compatibility `/cad/templates` and its preview keep the legacy prototypes explicitly experimental.
- `/cad/projects` supports scoped cursor reads, creation, historical revision reads, append, duplication and archival. `/cad/projects/:id/nesting`, `/cad/nesting/:id` and validation/cancel endpoints manage placement jobs. `/cad/projects/:id/exports` and `/cad/exports/:id` support request, status, cancellation and short-lived download.
- `/admin/cad/templates` supports versioned evaluation submissions, independent approval, publication and withdrawal. Studio CAD, Personal Cutting CAD and CAD template review are the Expo entry points.
- API contracts are generated in backend `openapi.json` and frontend `src/types/api.generated.ts`.

## Security verification

The API validates active workspace membership and granular permissions before scoped SQL reads and commands. Browser database roles cannot read private project versions, outputs or draft template definitions directly. Separate worker permissions cover only job sources and results. Production output attempts are denied. Signed downloads first enforce project scope and expire after 60 seconds. JSON formula and numeric constraints limit expression work. The service applies mutation rate limits, a six-active-job cap and independent output validation.

The tests exercise same-account organization switches, another account's personal project, role restrictions, a worker with limited grants, browser-role denial, stale writes, review separation, cancellation and cross-workspace downloads. Hosted Supabase Storage access and role provisioning remain release checks. [Governance](CAD_TEMPLATE_GOVERNANCE.md).

## Acceptance and remaining work

- **A–G** exercised zoom and resize invariance, equivalent units and determinism, self-crossing rejection, individual allowances, marker overlap and directional rotation checks.
- **H** exercised frozen earlier revisions and immutable template formulas and review evidence. An explicit upgrade from one published evaluation template version to another preserved the earlier revision after withdrawal.
- **I** passed digital inspection on A4, A3 and full-size PDF. Physical printing remains open.
- **J** generated an evaluation revision from a confirmed garment’s pinned measurement, kept its source after remeasurement and protected the material estimate. A production garment needs a sourced, approved template.
- **K** blocks production exports and visibly watermarks evaluation files.
- **L** revalidates manual geometry, preserves the override and raises a review issue. Approval invalidation on an approved production pattern remains unexercised.
- **M** passed workspace and personal isolation and direct database read restrictions in local integration tests.

Open CAD scope includes general polygon Boolean topology, exact tangential curve intersections, advanced dart transfers and fit transformations, sustained device profiling, production grading rules and nested-size display, native file sharing and verified design software interchange.

## Tests, builds and visual evidence

### Automated tests

- Backend Vitest passed 85 tests across 17 suites, including plan, persistence, private downloads, reviewer independence and regression suites. HTTP tests used local loopback and disposable PGlite data. Storage was mocked.
- Frontend Jest passed 16 tests across three suites. The final locked install required an explicit declaration of the existing Babel runtime so generated test imports resolve on a clean installation.
- The backend build and CAD-focused ESLint checks passed. Frontend TypeScript and CAD-focused ESLint passed. The Node and Metro engine checks matched generated bytes and all 26 file hashes.

### Build and visual checks

Expo exported Web, Android and iOS bundles. Chrome exercised the Studio canvas at 390 × 844 and 1280 × 850, including zoom invariance, equivalent units, control-point drag, save, marker planning, evaluation file status and historical reopening. The follow-up Chrome run opened a published definition, reopened saved marker revisions at 240 mm and 255 mm and requested a plotter PDF from its sheet preview. Android ran the reference canvas in Skia on a disposable Pixel 9a emulator. Pan and zoom preserved the 145 × 230 mm curved panel readout. The two-point tool then reported 71.49 mm. iOS runtime and signed release builds remain open. [Visual evidence](../../frontend/docs/cad-verification/README.md).

### Reproduction

From `backend/` in a paired checkout, run `pnpm cad:check`, `pnpm build`, `pnpm test` and `node --import tsx scripts/verify-cad-artifacts.ts <output-directory>`. From `frontend/`, run `pnpm typecheck` and `pnpm test --runInBand --no-watchman`. Use the standard Expo development build for native runtime checks.

### Native release performance

An Android debug emulator sample before the cached-grid change during pan, zoom and measurement captured 120 frames at 17 ms p50 and 53 ms p95, with Android reporting 109 janky frames. Total app PSS was 714,264 KiB (697.5 MiB). These measurements describe the emulator development build. Representative physical-device release frame timing, memory and weak-network tests remain open.

## Files changed

- Backend canonical engine, project, processing, export and governance applications under `src/modules/cad`, router and worker registration, existing storage helper integration, CAD tests and the artifact build and verification scripts.
- Migrations `0042`–`0046`, generated `schema.sql`, OpenAPI, seed review-status corrections and the CAD documentation set.
- Frontend generated engine, Native Skia and Web SVG canvas, project workspace, secure reference draft support, marker and export inspector, CAD paths and Studio/admin entry points. Legacy frontend formula and canvas prototypes were removed. Supporting changes include generated API types, screen inventory and verification images.

## Readiness verdicts

- **CAD engine · READY WITH CONDITIONS.** Analytic evaluation workflow with bounded simple contours and documented numerical limits.
- **Mobile CAD workspace · READY WITH CONDITIONS.** Evaluation workflow verified locally. Production release performance and the full platform matrix remain open.
- **Fabric nesting · READY WITH CONDITIONS.** Bounded evaluation markers. Human cutting, broader fabric cases and production benchmarks remain open.
- **Export engine · READY WITH CONDITIONS.** Digitally verified PDF and SVG evaluation output. Physical printing and external interchange remain open.
- **Reference Panels v1 · READY WITH CONDITIONS.** Analytic fixture for evaluation.
- **Basic fitted blouse · NOT READY.** Professionally sourced drafting and fitting evidence required.
- **Princess blouse, straight kurti, basic sleeve and formal shirt · NOT READY.** Independent evidence and production validation required for each family.
- **Other garment categories · NOT READY.** The template contract is available.
- **Production cutting · NOT READY.**
- **Phase 08 · NOT READY.**
