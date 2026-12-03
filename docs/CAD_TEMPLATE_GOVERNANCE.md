# CAD template governance

Administration offers JSON authoring, fixture preview, immutable draft creation, review, publication, withdrawal and deprecation. The database assigns the next version under a family lock and freezes definitions and reference cases at creation. Edits become a new version. Review records preserve the reviewer, timestamp, stated source, credentials, evidence and limitations.

The policy separates `cad.templates.author` from `cad.templates.review`. A reviewer cannot approve a version they authored. The author submits a draft, an independent reviewer approves it, and an authorized reviewer publishes it. For example, direct draft publication returns a conflict. Publishing followed by withdrawal removes it from the public-facing authenticated evaluation catalog while the historical definition remains available to authorized admins.

Every authored version must pass declared numeric reference cases before it can be stored. A review credential field records the submitted assertion. Formal qualification checks, physical samples, licensing review and production approval require an established governance process. The current administration permits evaluation publication. Production use remains blocked in the data and export contracts.


Published definitions are available through `GET /cad/template-library/:id`. Project creation and regeneration require a published version and the compatible engine version. A project can explicitly adopt a newer published version in the same family. Saved revisions retain their own definition, captured measurements and geometry. Withdrawal blocks new evaluation drafts on that version and preserves earlier revisions and outputs.
