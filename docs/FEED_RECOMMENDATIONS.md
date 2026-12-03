# Feed recommendations

The feed first filters for publication, ready managed media, active publisher, audience and account blocks. Hidden videos and muted creators are excluded from discovery. Saved items still require current visibility. A guest receives chronological candidates. Personalization adds three points for a followed creator, two for a preferred topic and one for a preferred language. The viewer can turn personalization off.

The feed uses an anchor time and a keyset cursor ordered by score, publication timestamp and UUID. Cursors bind to the viewer and the supplied filters. Explicit preference or follow changes during pagination can change candidate ranks. Search uses PostgreSQL full-text matching for titles, captions and descriptions, with exact hashtag matching. Moderation eligibility still applies to search and related items. Product, business, CAD, topic and language filters support contextual discovery.

The first version uses declared preferences and follows. Interaction-based ranking, diversity constraints, language stemming quality, experimentation and load-tested recommendation jobs remain open.
