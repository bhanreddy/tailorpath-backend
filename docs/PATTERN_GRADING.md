# Pattern grading

`evaluateGradePlan` takes a base measurement input, a matching template ID and version, a base size label and sourced per-size point deltas. It creates new point expressions scoped to the specified piece and reapplies the original topology and seam validation. The base input stays fixed.

For example, two 20 mm horizontal offsets enlarge only the right edge of the straight reference panel. Its 200 mm assembly seam remains unchanged. A policy that changes a mating seam independently can trigger the seam-mismatch check.

The analytic fixture exercises the data contract. Production size charts, reviewed garment rules, nested size display and size-specific output remain gated on approved evidence. Customer-measurement drafting uses a separate input contract from standard-size grading.
