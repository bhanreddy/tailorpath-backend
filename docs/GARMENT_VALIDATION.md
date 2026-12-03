# Garment and project validation

The reference fixture proves deterministic construction, physical units, closed contours, per-edge allowance, grainline and seam compatibility. The fitted blouse needs traceable licensed base-block rules, measurement landmarks, wearing ease and material assumptions, independent reference dimensions and completed fitting evidence. Existing princess blouse, straight kurti, basic sleeve and formal shirt prototypes are experimental.

A reference project reports geometry pass or fail separately from template review. Blocking codes cover topology, collapsed allowance, grainline and seam mismatch. Manual control changes emit a review warning and trigger full validation. The engine and export boundary require separate production authorization. An evaluation template always produces `productionEligible: false`.

For the default fixture the matching vertical edges each measure 200 mm. The straight panel uses 10 mm each on the top and sides and 20 mm at the hem, giving a 140 × 230 mm cut outline. A 300 mm inward control override crosses the assembly side and fails with `SELF_INTERSECTION`. A 3 mm unexpected seam difference fails against the 0.1 mm fixture tolerance.

Curved lengths use a bounded numeric approximation. Treat production dart closures, gathers and grading balances as independent review items for each method. Physical fitting and printing remain distinct acceptance checks.


## Fitted blouse reference candidate

NIMI’s *Sewing Technology CITS, Trade Practical, Volume 2*, Exercise 37, covers a fitted blouse through drafting, master-pattern preparation and sewing. It provides a training measurement set and construction instructions. The publisher states that reproduction requires authorization. TailorPath needs a lawful drafting source, clarified CAD rules for hand-shaped curves and dart closure, independently measured pattern dimensions, and fitting evidence for the intended size and fabric ranges. The training exercise remains a review reference. [Bharat Skills NIMI Exercise 37 and copyright notice](https://bharatskills.gov.in/pdf/E_Books/CITS/431/English/Sewing%20technology%20%28Trade%20Practical%29%20-%20%28Volume%20-%202%29.pdf).
