# Organizations and workspace membership

A profile can own one organization and belong to several others. An organization has a business category, profile, activity flag, verification state and one canonical owner. Creation inserts the owner membership in the same transaction. Existing `dispatch` membership is displayed as Fulfillment operator.

An identity can manage its organization before professional verification. Approved professional functions have separate workspace eligibility. Workspace availability is built from current active membership, approved organization status and active professional grants. A personal workspace is always available to an active account.

## Invitations and ownership

An invitation uses a random token with a SHA-256 digest in the database and a seven-day deadline. The token or an in-app invitation ID identifies the invitation. Acceptance and rejection additionally require the authenticated profile's confirmed email to match. An organization row lock serializes revocation, response and ownership changes. An existing active membership retains its role on invitation acceptance.

The owner can transfer to an active member with an explicit confirmation. The previous owner becomes a manager, pending invitations are revoked, and existing professional grants are disabled. A previously approved organization moves to re-verification. The new owner follows the applicable partner application flow. Removal or demotion of the current owner requires a transfer first.

Staff role permissions and overrides are local to a single membership. Managers may manage non-manager staff. Owners control management grants and transfers. Suspension hides all organization workspaces and prevents member, invitation and organization management.

See [Authorization](AUTHORIZATION.md) and [Frontend workspace navigation](../../frontend/docs/WORKSPACE_NAVIGATION.md).
