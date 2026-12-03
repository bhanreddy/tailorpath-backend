# Administrative authorization

Administrative access uses existing `roles`, `role_permissions`, and `user_roles`. Only active approved grants on active profiles are effective. New routes evaluate platform grants independently of ordinary personal and organization permissions. A Super Administrator receives explicit grants. The administrative session response provides the currently effective platform-wide permissions for navigation.

## Role assignments

- **Super Administrator** has platform publishing control, identity and privacy administration, administrative role requests, and governance audit access. Explicit commerce, marketplace, service, finance, and CAD grants issued by earlier migrations are retained for compatibility. Approval and execution of administrative role changes require separate assignments.
- **Legacy Administrator** retains identity, privacy, commerce, service, marketplace, and CAD authoring permissions already granted. **Marketplace Operations** retains marketplace, commerce, service, and partner operations permissions.
- **Partner Operations Manager** can read submitted applications, access verification evidence after recent TOTP, and record decisions. **Commerce Administrator** operates catalog and commerce queues. **Service Operations Manager** operates bookings, dispatch, and service exceptions.
- **Finance Operator** retains commerce and service financial access. **Support Agent** retains its own support permission and has no finance grants. A dedicated finance approver role with per-operator limits and a cross-domain support workspace remain open.
- **Content Moderator** retains video moderation. **CAD Reviewer** has the explicit CAD reviewer permission.
- **Organization Reviewer** reads a limited summary for one explicitly assigned active organization. Organization membership and the workspace selector do not confer this access.
- **Access Requester, Access Reviewer, and Access Executor** have separate permissions and the workflow enforces distinct identities. **Administrative Auditor** can inspect the governance audit projection.

Roles for institutional operations, support supervision, trust and safety, CMS, analytics, and system operations require their domain workflows and policy definitions before provisioning.

## Session policy

Administrative access requires a live Supabase session and a signed AAL2 access token with a TOTP verification timestamp. PostgreSQL confirms that the account still has a verified TOTP factor. Privileged sessions end eight hours after the Supabase session was created, or earlier when Supabase expires that session. Admin changes and restricted evidence require a TOTP verification within five minutes. Existing user and IP limits guard the API. Supabase handles TOTP challenge limits. The current API per-user limiter is process-local.

Ending access in the admin workspace revokes privileged use of the current session and leaves personal access available. Removing the corresponding Supabase session denies access entirely. Account-wide administrative suspension and restoration are documented in the [operational runbook](OPERATIONAL_RUNBOOKS.md). Supabase claim semantics and TOTP behavior are described in the [JWT claims reference](https://supabase.com/docs/guides/auth/jwt-fields), [session guide](https://supabase.com/docs/guides/auth/sessions), and [TOTP documentation](https://supabase.com/docs/guides/auth/auth-mfa/totp).
