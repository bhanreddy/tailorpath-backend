import { compileTemplate, type TemplateDefinition, type PatternInput } from './pattern.js';
import type { Expression, FormulaDefinition } from './formulas.js';

const SOURCE = 'TailorPath independent analytic geometry fixture. Dimensions specified directly in millimeters.';
const ref = (id: string): Expression => ({ ref: id });
const constant = (literal: number): Expression => ({ literal });
const op = (operator: Extract<Expression, { op: string }>['op'], ...args: Expression[]): Expression => ({ op: operator, args });
const formula = (id: string, purpose: string, expression: Expression): FormulaDefinition =>
  ({ id, purpose, source: SOURCE, expression });

export const REFERENCE_TEMPLATE: TemplateDefinition = {
  schemaVersion: 1, id: 'geometry_reference', version: 1,
  name: 'Reference Panels', category: 'reference', purpose: 'reference',
  method: 'A rectangle and a quadratically curved panel share an equal vertical assembly edge.',
  source: SOURCE, fabricAssumptions: 'Stable, open, single-ply material for marker evaluation.',
  review: 'mathematically-tested',
  measurements: [
    { id: 'width', label: 'Panel width', meaning: 'Finished width of each panel before curvature or allowance.', min: 60, max: 500 },
    { id: 'height', label: 'Panel height', meaning: 'Shared length of the vertical assembly edges.', min: 80, max: 700 },
  ],
  parameters: [
    { id: 'bow', label: 'Curve control offset', meaning: 'Outward shift of the outer edge control point.', min: 0, max: 90, defaultValue: 30, category: 'design' },
    { id: 'seam', label: 'Seam allowance', meaning: 'Outward allowance on the top and assembly edge.', min: 0, max: 35, defaultValue: 10, category: 'seam' },
    { id: 'hem', label: 'Hem allowance', meaning: 'Allowance along the lower edge.', min: 0, max: 50, defaultValue: 20, category: 'hem' },
  ],
  formulas: [
    formula('zero', 'Place the local piece origin.', constant(0)),
    formula('mid_x', 'Center the grainline between the straight panel boundaries.', op('divide', ref('width'), constant(2))),
    formula('mid_y', 'Center the curve control along the height.', op('divide', ref('height'), constant(2))),
    formula('grain_a', 'Place the first grainline endpoint one quarter down.', op('divide', ref('height'), constant(4))),
    formula('grain_b', 'Place the last grainline endpoint three quarters down.', op('multiply', ref('grain_a'), constant(3))),
    formula('control_x', 'Place the outer curve control left of the local origin.', op('subtract', ref('zero'), ref('bow'))),
  ],
  pieces: [
    {
      id: 'curved_panel', name: 'Curved panel', start: ['zero', 'zero'],
      edges: [
        { id: 'top', role: 'outline', to: ['width', 'zero'], allowance: 'seam' },
        { id: 'assembly', role: 'assembly', to: ['width', 'height'], allowance: 'seam' },
        { id: 'hem', role: 'hem', to: ['zero', 'height'], allowance: 'hem' },
        { id: 'outer_curve', role: 'outline', to: ['zero', 'zero'], controls: [['control_x', 'mid_y']] },
      ],
      grainline: [['mid_x', 'grain_a'], ['mid_x', 'grain_b']],
      cutQuantity: 1, material: 'main', rotation: 'reverse',
      notches: [{ edge: 'assembly', at: 0.5, count: 1 }],
    },
    {
      id: 'straight_panel', name: 'Straight panel', start: ['zero', 'zero'],
      edges: [
        { id: 'top', role: 'outline', to: ['width', 'zero'], allowance: 'seam' },
        { id: 'outer', role: 'outline', to: ['width', 'height'], allowance: 'seam' },
        { id: 'hem', role: 'hem', to: ['zero', 'height'], allowance: 'hem' },
        { id: 'assembly', role: 'assembly', to: ['zero', 'zero'], allowance: 'seam' },
      ],
      grainline: [['mid_x', 'grain_a'], ['mid_x', 'grain_b']],
      cutQuantity: 1, material: 'main', rotation: 'reverse',
      notches: [{ edge: 'assembly', at: 0.5, count: 1 }],
    },
  ],
  seams: [{ id: 'panel_join', first: ['curved_panel', 'assembly'], second: ['straight_panel', 'assembly'], differenceMm: 0, toleranceMm: 0.1 }],
};

export const REFERENCE_INPUT: PatternInput = {
  measurements: { width: { value: '120', unit: 'mm' }, height: { value: '200', unit: 'mm' } },
  parameters: {},
};
export const referencePattern = compileTemplate(REFERENCE_TEMPLATE);

export const BLOUSE_REQUIREMENTS = {
  category: 'blouse',
  name: 'Basic fitted blouse',
  review: 'experimental',
  generationEnabled: false,
  measurementContract: [
    { id: 'bust', meaning: 'Full bust circumference' },
    { id: 'waist', meaning: 'Waist circumference at the block baseline' },
    { id: 'shoulder', meaning: 'Shoulder span using the selected drafting method' },
    { id: 'length', meaning: 'Bodice length using the selected drafting baseline' },
    { id: 'armhole', meaning: 'Armhole measurement using the selected drafting method' },
  ],
  requiredEvidence: ['Licensed drafting reference and measurement protocol', 'Independent block dimensions and seam balances', 'Fabric and ease rules', 'Pattern-maker review and sample fitting'],
} as const;
