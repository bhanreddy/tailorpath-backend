# Logistics integration

Checkout uses approved fixed rates by inventory location and destination PIN. Configure shipping minor units, inclusive shipping tax, COD allowance and maximum. With no valid rate or adequate single-location stock for a group, the quote is unserviceable.

A seller records package weight and dimensions, carrier and actual AWB. The status marks handover and commits held inventory. Platform operations record delivered, attempted delivery failure, out for delivery and return-to-origin events. The customer sees carrier, AWB and an event timeline. Reverse-pickup booking, label purchase, automatic courier selection and courier billing require an approved carrier workflow.

Set `LOGISTICS_PROVIDER=shiprocket`, `SHIPROCKET_EMAIL` and `SHIPROCKET_PASSWORD` for the on-demand operations refresh endpoint. It uses Shiprocket's authenticated tracking lookup for a Shiprocket-tagged AWB and applies recognized transitions against the matching record. This adapter is read-only at the provider. No externally billable logistics action is enabled. Verify the actual merchant account, known AWBs, pickup locations, COD remittance and RTO evidence in staging. [Shiprocket API and shipment status codes](https://apidocs.shiprocket.in/?version=latest).
