# Digital subscriptions

A membership product maps to versioned store SKU identities and a frozen set of course benefits. It shares the existing digital account binding and entitlement evaluator. Native store plans own pricing, renewal and billing. There are no default paid plans in the database seed.

Store snapshots retain subscription status, auto-renewal state, current period, provider reference and latest verification time. Access is bounded by the current period and provider decision. A canceled subscription with remaining paid time can continue. Provider-authorized grace is supported only when the response supplies an access-granting status and a future current-period end. An expired, paused, unknown or retry-only subscription cannot authorize access. A later verified renewal can restore access without duplicating the record.

Examples. Turning off auto-renewal leaves an active course available until its paid-period end. A verified renewal extends the existing period, while an unrelated course purchase remains independent of either subscription state.

Upgrade and downgrade commercial rules, provider sandbox testing of grace and paused states, native management screens, subscription revenue allocation and organization membership plans remain pending.
