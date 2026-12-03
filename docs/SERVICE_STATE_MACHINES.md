# Service state machines

- A booking moves through awaiting payment or requested, assigned, scheduled, en route, inspection, quote pending, quote approved, repair in progress, completion pending and completed. Cancellation, technician no-show, operational exception and dispute have explicit transitions.
- A visit moves through hold, offered, scheduled, in progress and completed. Expired, replaced, cancelled and no-show appointments remain in history. A payment can settle while the appointment remains in reconciliation.
- Inspection is recorded after arrival verification. A repair starts only after a verified inspection and approved payable work, a funded fixed service or a covered warranty visit.
- Pending quotes can be approved, declined, marked for clarification or superseded. Quote approval and payment intent are separate. Expired approved quotes release their part reservations and require fresh approval for a revision.
- The customer confirms the technician's reported work. Warranty claims and disputes retain their own state and audit history. Settlement records have a separate internal approval lifecycle.
