# Engagement analytics

Signed-in native player sessions and the progressive browser fixture send cumulative active playback. The server binds a session UUID to its viewer and video. It caps accepted seconds by elapsed wall time, media duration and the session window. Monotonic updates absorb retries. Start requests are subject to an hourly viewer limit. A qualified view requires three seconds or the full duration for a shorter clip. The 30-day view rollup counts one viewer per video per UTC day.

Creator analytics aggregate qualified views, accepted watch seconds, current reactions, verified product referrals and attributed order lines. Browser HLS iframe playback currently has no first-party playback telemetry. Guest playback is excluded from person-based counts. Client playback signals are bounded estimates and can be manipulated by a determined authenticated client.

History is visible to its account and can be cleared. The query horizon is 30 days. A production retention schedule and automatic purge still need to be configured. Creator insights expose aggregates without buyer identities.
