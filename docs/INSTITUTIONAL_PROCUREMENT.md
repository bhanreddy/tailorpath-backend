# Institutional procurement

Create an institution with the existing organization endpoint. Its owner submits an `institution` partner application through the existing review queue. Approval enables the institutional workspace. A legal name, GSTIN or PAN change on an approved institution requires re-verification. An operator marks the original partner application for re-verification so the owner can resubmit updated evidence. Private registration documents use the existing verification Storage path.

The approved owner sets the buyer type, procurement and finance contacts, units, membership assignments, budgets and approval policies. Business units, departments, campuses, branches, cost centers, projects and delivery locations share a tree with same-organization parent links. A department role applies to its exact department. Organization-scoped role assignments apply across departments. Unit code and hierarchy are stable in the current API.

Requisitions record a requesting department, category, purpose, delivery target, estimated INR minor units, organizational references and delivery-specific lines. Aggregate sizes total the approved piece count. Submitting freezes the approval subject at the current version. Requesting changes, rejecting or withdrawing allows an authorized requester to create a later immutable revision. The department controls access to both the current and requested historical revision.

Example. A buyer requests 1,200 uniforms for North Campus and 800 for South Campus. Each line keeps its own address reference and size distribution. A department manager assigned to Facilities cannot create a requisition for Uniforms unless separately assigned there.
