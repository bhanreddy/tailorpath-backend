# Institutional invoice matching

**Current status · planned.** Three-way matching needs a pinned purchase order version, approved goods receipt and an authenticated supplier invoice. The current purchase order captures amount, quantities, stated tax and party identity as inputs. [Purchase orders](PURCHASE_ORDER_ARCHITECTURE.md)

Match by line, approved amount, currency and accepted quantity. Consider prior matched invoices and credits. Track discrepancies as reviewable cases and preserve authorized decisions, reasons and source evidence.

If 1,200 of 2,000 pieces have been accepted, an invoice for 1,300 needs review. A later approved credit note should reverse its documented payable impact and preserve the source invoice and prior match.
