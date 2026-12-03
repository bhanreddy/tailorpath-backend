# Studio CAD handoff

Read `GET /api/v1/studio/orders/{orderId}/garments/{garmentId}/cad-context` with the bearer token and Studio organization header. The same access rules as the garment view apply. An authorized pinned revision is required.

Contract version 1 contains the organization, order, garment and garment type identifiers, captured revision identity, original units and exact canonical microns, template snapshot and applicable garment specification. The response contains `geometryStatus: not_generated`. For example, an earlier shirt order keeps its original chest revision when the customer is remeasured, and an alteration without a pinned revision returns HTTP 404.

The handoff endpoint supplies source measurements. Pattern generation and outputs use separate CAD endpoints.

## Phase 07 integration

A garment with pinned measurements can open the CAD tab from its Studio detail. The workspace reads the same versioned handoff and shows entered units and normalized millimeters after checking the captured conversion. Scope comes from the authenticated user and the verified active organization.

Published evaluation definitions may declare a `studioMapping` with the garment type ID, measurement template ID and version, and an explicit CAD-field-to-Studio-field map. Each required CAD dimension needs a distinct source field. `POST /cad/template-library/:id/studio-input` resolves the confirmed garment and verifies those exact identities and micron conversions. `POST /cad/projects` accepts the order and garment IDs and an empty manual measurement object. The service captures only mapped readings, their original text and units, exact microns, source revision and measurement date. The project stores the Studio order and garment association. Subsequent revisions read this frozen source.

For example, the test mapping `width → across` keeps the original `12.000 cm` after the customer is remeasured at `13 cm`. A different measurement-template version, an unconfirmed garment or another workspace cannot supply that snapshot. Linked projects require both Studio orders and measurements permissions in addition to CAD access, including when their marker or export is opened.

`GET /studio/orders/:id/garments/:garmentId/cad-estimates` reads the latest validated marker per job for the current CAD project revision. Studio displays per-marker length by material. These estimates are separate from garment order quantity, procurement, custody and stock movement. Reference Panels v1 uses manual dimensions.

Personal and organization revision APIs are under `/api/v1/cad`. Omitting the organization selects personal projects. Passing a verified Studio organization selects that business scope. Revision, marker and export data use the same project scope. A saved revision checksum covers its canonical JSONB content, including the input snapshot and engine version. See [CAD architecture](CAD_ARCHITECTURE.md).
