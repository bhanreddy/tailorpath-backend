# Catalog design

## Canonical products and variants

`products` holds canonical descriptions, brand, category, manufacturer, model, condition, origin, compatibility, warranty and tax metadata. `product_variants` holds explicitly defined combinations and stable UUIDs. A category can inherit attributes from its ancestors and override an assignment on a child category. Category retirement hides the descendant branch from discovery and keeps historical references intact.

Product and variant attribute values are normalized into separate tables. Descriptive attributes can have several values. For example, a presser foot can list several compatible machine models, and a fabric variant can identify cotton, natural color and 112 cm width. Variant combinations are unique among active variants. Once a seller SKU references a variant, its unit and combination are locked. A different configuration requires a separate variant.

`specifications` and saved revisions use JSONB for presentation and historical snapshots. Search and filters use category, brand and indexed attribute fields. An administrator controls tax classification within the existing category and product fields.

## Lifecycle

A seller can create and update its own draft, then submit a specific revision. An operator starts review and can publish, reject or request changes. Corrections return to review after resubmission. Administrators can unpublish or archive a product and revise an unpublished product before resubmission. Published product information can affect every seller, so seller access remains limited to unpublished proposals.

Review history retains decisions, reasons and revision numbers. Publication checks active categories, variants, required attributes, media decisions and duplicate canonical products. Operators see likely matches by title similarity and model number. Approved sellers attach eligible offers to an existing product when there is a match.

## Photographs

The API validates image type and size before storing files in `catalog-private`. File names derive from product and media UUIDs. Seller reads and changes require access to the proposal. Upload progress and retries use the shared Expo uploader. A catalog operator reviews the private image and can approve or reject it. Catalog publication is blocked while media decisions are pending.

An approved image attached to a visible product has a public API resolver that returns a temporary signed link. Optional Supabase image transforms provide thumbnail, detail and full-screen sizes. The maintenance command removes abandoned, rejected and removed private objects. Seller image replacement creates a new object and retires the prior record.
