# Restricted formula engine

A node is a numeric literal, a named reference, an allowlisted operation or a conditional. Each formula declares its ID, purpose and source. Operators include basic arithmetic, `abs`, `min`, `max`, `sqrt`, `sin`, `cos`, `atan2`, two numeric comparisons, `distance` and `lerp`. Trigonometry uses radians. Conditionals treat zero as false and evaluate only the selected branch.

For example, `mid_x` in the reference template divides the panel width by two for the grainline location. `control_x` subtracts the curve offset from the piece origin. Formula sources and descriptions are in the [reference definition](../src/modules/cad/engine/reference.ts).

Compilation validates shapes, arities, unknown references and cycles. It bounds inputs plus formulas to 256 variables, expression depth to 24 and the combined AST to 2,048 nodes. Nonfinite arithmetic and absolute values above 10¹² fail explicitly. JSON remains data throughout.

A session validates a complete input set and evaluates formulas in dependency order. It skips a cached node if all upstream values remain equal. Changing only `bow` recalculates `control_x`. Changing panel height recalculates the vertical midpoint and grainline positions. A failed evaluation leaves the previous cache intact. Geometry and validation are rebuilt from the resolved variables after each committed edit.
