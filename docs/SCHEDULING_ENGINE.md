# Scheduling engine

Visits use UTC timestamps and display Asia/Kolkata time. Candidate windows are evaluated on local half-hour starts, with a 30-minute lead, within the published 30-day horizon. Availability configuration leaves earlier appointments intact.

PostgreSQL GiST exclusion constraints prevent overlap across all active technician blocked ranges and active customer appointment ranges. A technician's range includes the appointment and travel buffer. Adjacent half-open ranges are allowed. Row locks serialize capacity checks and booking acceptance. Losing reservations return conflict with no partial booking, payment intent or stock holds.

A payable booking holds a provisional visit for 12 minutes. Valid payment promotes it to a response-deadline offer or scheduled visit according to policy. Expiry and capture lock the same booking. The reaper releases stale holds and sends late captures to the shared refund queue. Reschedule and follow-up append an appointment record. No-show requires 15 minutes to have elapsed and preserves earlier visit records.
