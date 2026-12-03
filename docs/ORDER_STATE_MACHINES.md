# Order state machines

- Checkout moves from quoted to awaiting payment to confirmed, or from quoted or awaiting payment to expired. An unmatched capture can put an expired checkout under reconciliation while its order stays cancelled.
- Vendor fulfillment moves from confirmed through processing, packed and optionally ready for pickup. Actual handover sets shipped and commits stock. A shipment may then enter out for delivery, delivered, delivery failed or returned to origin. Carrier recovery can deliver after an attempted failure.
- Parent state derives from vendor states. One seller can be cancelled while another is still active. Buyer, seller and admin projections expose only the events and fields their role permits.
- A request moves through review or approval, physical receipt and inspection. An inspected refund needs finance approval and provider confirmation. An inspected replacement needs recorded handover with stock commitment and then verified courier delivery.
- Approving a settlement authorizes internal earnings for payout operations. Provider execution and bank confirmation are separate release dependencies.
