# Authorization enforcement

- A bearer token supplies the verified user and session IDs. Current application roles and memberships come from PostgreSQL. Editable auth metadata and request bodies supply zero grants.
- Global role grants have a null organization ID. Organization grants are loaded only for a live membership in the requested `X-Organization-Id`. Platform operations roles cannot come from an organization-scoped grant.
- Organization paths use the verified caller ID and the route's organization ID as lookup inputs. Each tenant query or transaction checks membership or reads data under an ownership predicate. Owner and manager privileges, explicit overrides, and organization state are evaluated in PostgreSQL.
- Platform actions require current global permissions such as `users.suspend` or `partners.approve`. Reviewers cannot approve their own applications. Ordinary administrators cannot suspend administrators or super administrators. Super administrators cannot be suspended through the public API.
- Identity writes run through Express. Direct PostgREST grants are removed for sensitive tables. Identity routines have explicit execution grants. The Storage policy blocks authenticated and anonymous direct access to verification documents, including a document in the caller's own path.
- A current membership is required for workspaces. An active approval and corresponding role are required for Tailor Studio, vendor, technician, and creator capabilities.
- Bootstrap staff platform grants through a restricted operator database process after the user has authenticated. Confirm the UUID in Supabase Auth. Audit the intended role and ticket before issuing the grant. Public onboarding assigns the customer role.

Two concrete boundaries are tested. An invitation or workspace ID from an unrelated organization never grants visibility. After a technician application is suspended, the same still-valid session immediately loses `bookings.accept`.
