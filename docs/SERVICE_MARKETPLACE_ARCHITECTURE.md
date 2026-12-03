# Service marketplace architecture

Service bookings keep their own appointments, assignments, inspections, quotes, work reports and warranties. They use marketplace catalog models and physical SKU balances, Phase 02 identity and partner approval, and the shared Razorpay, payment inbox, refund, ledger, job and push infrastructure. Express routes use verified actor identities and PostgreSQL enforces the transitions.

Initial matching uses an approved technician role, skill, brand, exact PIN, active coverage, real availability and daily load. An acceptance offer is the default. Automatic assignment requires an explicit service policy. Operations can select a qualified technician for rerouting. Unconfigured or unavailable service produces an explicit availability state.

Use `SERVICE_BOOKINGS_ENABLED` and `SERVICE_ONLINE_PAYMENT_ENABLED` to activate independently. Both default to false. Booking switches require managed Auth, operational schedules and provider testing before customer release. Product checkout gates remain separately controlled. [Implementation report](PHASE_05_IMPLEMENTATION_REPORT.md).

The benchmark covered mature marketplace patterns the user requested: verified service providers, appointment selection, inspection-led approval of itemized work, and post-service warranty. TailorPath uses its native design tokens and sewing-machine workflow. [Urban Company appliance-service example](https://www.urbancompany.com/delhi-ncr-refrigerator-repair).
