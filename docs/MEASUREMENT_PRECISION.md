# Measurement precision

Retain `value` and `unit` as entered. The authoritative normalization also records an exact decimal string in `microns` and a derived numeric `mm` for the geometry engine. The parser follows Tailor Studio's current syntax and uses fixed 1/10,000-micron ticks inside JavaScript's exact integer range.

- `6.3500 cm`, `63.5 mm` and `2 1/2 in` each produce `63500` microns. The trailing zeros remain in the captured input.
- `34 1/64 in` produces `863996.875` microns. `0.0001 mm` produces `0.1` micron.

Decimal inputs support four digits before and four after the decimal point. Fractional inches allow proper binary fractions with denominator 2 through 64 and an optional whole number. Exponents, blank entries, negative values, trailing input and unsupported denominators are rejected. Template-specific bounds and relationship checks run after normalization.

The Studio comparison checks the exact captured conversion independently. CAD's reference project persistence stores manual snapshots and keeps Studio measurement and order records untouched. See [Studio handoff](CAD_INTEGRATION_CONTRACT.md).
