# App Store and Play billing

Policies were reviewed on 29 November 2026. Recheck current official policies, distribution agreements, country eligibility and enrollment rules for the release submission.

Apple’s guidelines require in-app purchase for digital functionality or content under its standard App Store rules. External purchasing disclosures and links depend on the storefront and the applicable program. TailorPath’s selected policy is to use native Apple in-app purchase for mobile offers and keep alternative billing unavailable. [App Store Review Guidelines, section 3.1](https://developer.apple.com/app-store/review/guidelines/)

Google Play requires its billing system for in-app digital content in the standard Play distribution flow, with exceptions defined in the Payments policy. TailorPath’s selected policy is to use Play Billing and keep alternative billing unavailable. [Google Play Payments policy](https://support.google.com/googleplay/android-developer/answer/9858738?hl=en)

Examples. A configured digital course on iOS uses its StoreKit SKU and store-supplied price. A pattern with no eligible Play SKU shows no purchase action. A digital mobile offer has no Razorpay fallback, external checkout URL, QR payment or physical address step.

Release evidence required includes native account switching, pending transactions, app restart, restoration, store acknowledgements, refunds, expiry, missing or inactive SKUs, localized prices, management links and provider notifications. Test each in the Apple and Google sandbox environments with a signed or appropriately distributed build. Record approval and working legal subscription disclosures separately. [Apple IAP setup](https://developer.apple.com/help/app-store-connect/configure-in-app-purchase-settings/overview-for-configuring-in-app-purchases) · [Google Play Billing testing](https://developer.android.com/google/play/billing/test)
