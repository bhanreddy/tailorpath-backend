import { CAD_ENGINE_VERSION } from './version.js';
import { CadError } from './errors.js';
import { curveLength, flattenContour, flattenCurve, evaluateCurve } from './curves.js';
import { compileFormulas, isFormulaIdentifier, type FormulaDefinition } from './formulas.js';
import { bounds, distance, line, quantizePoint, type Bounds, type Curve, type LineSegment, type Point2D, type Polygon } from './geometry.js';
import { assertSimplePolygon, locatePoint, offsetPolygon, signedArea } from './polygons.js';
import { normalizeMeasurement, type MeasurementInput, type NormalizedMeasurement } from './measurements.js';

type Ref = string;
export type SourcePoint = readonly [Ref, Ref];
export interface TemplateField {
  readonly id: string;
  readonly label: string;
  readonly meaning: string;
  readonly min: number;
  readonly max: number;
  readonly defaultValue?: number;
}

export interface TemplateParameter extends TemplateField {
  readonly category: 'design' | 'wearing-ease' | 'design-ease' | 'seam' | 'hem' | 'shrinkage';
}

export type EdgeRole = 'assembly' | 'hem' | 'fold' | 'outline';
export interface EdgeDefinition {
  readonly id: string;
  readonly role: EdgeRole;
  readonly to: SourcePoint;
  readonly controls?: readonly [SourcePoint] | readonly [SourcePoint, SourcePoint];
  readonly allowance?: Ref;
}
export interface PieceDefinition {
  readonly id: string;
  readonly name: string;
  readonly start: SourcePoint;
  readonly edges: readonly EdgeDefinition[];
  readonly grainline: readonly [SourcePoint, SourcePoint];
  readonly rotation: 'fixed' | 'reverse' | 'quarter-turn';
  readonly cutQuantity: number;
  readonly material: string;
  readonly mirrorPair?: boolean;
  readonly notches?: readonly { readonly edge: string; readonly at: number; readonly count: 1 | 2 }[];
  readonly darts?: readonly { readonly id: string; readonly apex: SourcePoint; readonly legs: readonly [SourcePoint, SourcePoint] }[];
}
interface SeamDefinition {
  readonly id: string;
  readonly first: readonly [string, string];
  readonly second: readonly [string, string];
  readonly differenceMm: number;
  readonly toleranceMm: number;
}
interface TemplateConstraint {
  readonly check: Ref;
  readonly message: string;
}

export interface TemplateDefinition {
  readonly schemaVersion: 1;
  readonly id: string;
  readonly version: number;
  readonly name: string;
  readonly category: string;
  readonly purpose: 'reference' | 'garment';
  readonly method: string;
  readonly source: string;
  readonly fabricAssumptions: string;
  readonly studioMapping?: {
    readonly garmentTypeId: string;
    readonly measurementTemplateId: string;
    readonly measurementTemplateVersion: number;
    readonly fields: Readonly<Record<string, string>>;
  };
  readonly negativeEase?: { readonly stretchPercent: number; readonly method: string };
  readonly review: 'experimental' | 'mathematically-tested' | 'reference-matched' | 'expert-reviewed' | 'production-approved';
  readonly measurements: readonly TemplateField[];
  readonly parameters: readonly TemplateParameter[];
  readonly formulas: readonly FormulaDefinition[];
  readonly pieces: readonly PieceDefinition[];
  readonly seams: readonly SeamDefinition[];
  readonly constraints?: readonly TemplateConstraint[];
}

export interface PatternEdge {
  readonly id: string;
  readonly role: EdgeRole;
  readonly curve: Curve;
  readonly allowanceMm: number;
  readonly lengthMm: number;
}

export interface PatternPiece {
  readonly id: string;
  readonly name: string;
  readonly edges: readonly PatternEdge[];
  readonly cutLine: Polygon | null;
  readonly bounds: Bounds;
  readonly areaMm2: number;
  readonly grainline: LineSegment;
  readonly cutQuantity: number;
  readonly material: string;
  readonly rotation: PieceDefinition['rotation'];
  readonly mirrorPair: boolean;
  readonly notches: readonly { readonly edge: string; readonly at: number; readonly count: 1 | 2; readonly point: Point2D }[];
  readonly darts: readonly { readonly id: string; readonly apex: Point2D; readonly legs: readonly [Point2D, Point2D]; readonly intakeMm: number }[];
}

export interface CadIssue {
  readonly code: string;
  readonly message: string;
  readonly severity: 'blocking' | 'warning' | 'info';
  readonly entityId?: string;
}
export interface PatternDocument {
  readonly schemaVersion: 1;
  readonly unit: 'mm';
  readonly engineVersion: string;
  readonly template: Pick<TemplateDefinition, 'id' | 'version' | 'name' | 'purpose' | 'review'>;
  readonly pieces: readonly PatternPiece[];
  readonly issues: readonly CadIssue[];
  readonly geometryValid: boolean;
  readonly productionEligible: boolean;
}
export interface PatternOverride {
  readonly pieceId: string;
  readonly edgeId: string;
  readonly control: 0 | 1;
  readonly point: Point2D;
}
export interface PatternInput {
  readonly measurements: Readonly<Record<string, MeasurementInput>>;
  readonly parameters: Readonly<Record<string, number>>;
  readonly overrides?: readonly PatternOverride[];
}
export interface PatternGeneration {
  readonly measurements: Readonly<Record<string, NormalizedMeasurement>>;
  readonly parameters: Readonly<Record<string, number>>;
  readonly overrides: readonly PatternOverride[];
  readonly document: PatternDocument;
  readonly recalculated: readonly string[];
}

const NOTCH_PARAMETER_LIMIT = 128;

function fail(message: string, id?: string): never {
  throw new CadError('INVALID_FORMULA', message, id);
}

function checkedRange(field: TemplateField, input: number | undefined): number {
  const value = input ?? field.defaultValue;
  if (value === undefined || !(value >= field.min && value <= field.max)) {
    throw new CadError('INVALID_INPUT', field.label + ' must be between ' + field.min + ' and ' + field.max + ' mm.', field.id);
  }
  return value;
}

export function compileTemplate(definition: TemplateDefinition) {
  if (definition.schemaVersion !== 1 || !isFormulaIdentifier(definition.id) || !Number.isSafeInteger(definition.version) || definition.version < 1 ||
    !definition.name || !definition.method || !definition.source || !definition.fabricAssumptions ||
    !(definition.pieces.length > 0 && definition.pieces.length <= 24) || definition.seams.length > 64 ||
    definition.pieces.reduce((sum,piece)=>sum+piece.edges.length,0)>256) fail('Invalid template metadata or entity limits.');
  const graph = compileFormulas([...definition.measurements, ...definition.parameters].map(({id})=>id), definition.formulas);
  // Compile bounded expressions first. Retain an independent JSON snapshot of structurally valid inputs.
  const template: TemplateDefinition = JSON.parse(JSON.stringify(definition));
  const fields = [...template.measurements, ...template.parameters];
  if (template.parameters.some((field)=>(field.category==='wearing-ease' || field.category==='design-ease') && field.min<0) &&
    !(template.negativeEase && template.negativeEase.stretchPercent>0 && template.negativeEase.stretchPercent<=100 &&
      template.negativeEase.method.trim())) fail('Negative ease requires documented stretch and a fit method.');
  for (const field of fields) {
    if (!field.label || !field.meaning || !Number.isFinite(field.min) || !Number.isFinite(field.max) ||
      field.max < field.min || (field.defaultValue !== undefined && !(field.defaultValue >= field.min && field.defaultValue <= field.max))) {
      fail('Template field has invalid bounds or metadata.', field.id);
    }
  }
  const measurementIds = new Set(template.measurements.map(({ id }) => id));
  const parameterIds = new Set(template.parameters.map(({ id }) => id));
  const variables = new Set([...measurementIds, ...parameterIds, ...graph.order]);
  function ref(id: Ref): void {
    if (!variables.has(id)) fail('Geometry refers to an undeclared value.', id);
  }
  function pointRef(point: SourcePoint): void {
    if (!Array.isArray(point) || point.length !== 2) fail('Geometry points require two source coordinates.');
    point.forEach(ref);
  }
  const pieces = new Map<string, PieceDefinition>();
  for (const piece of template.pieces) {
    if (!isFormulaIdentifier(piece.id) || pieces.has(piece.id) || !piece.name || !isFormulaIdentifier(piece.material) ||
      !['fixed', 'reverse', 'quarter-turn'].includes(piece.rotation) ||
      !Number.isInteger(piece.cutQuantity) || piece.cutQuantity < 1 || piece.cutQuantity > 12 ||
      (piece.mirrorPair && piece.cutQuantity % 2 !== 0) || piece.edges.length < 3 || piece.edges.length > 64 ||
      (piece.notches?.length ?? 0) > NOTCH_PARAMETER_LIMIT || (piece.darts?.length ?? 0) > 24) {
      fail('Piece metadata or topology is invalid.', piece.id);
    }
    pieces.set(piece.id, piece);
    pointRef(piece.start);
    piece.grainline.forEach(pointRef);
    const edgeIds = new Set<string>();
    for (const edge of piece.edges) {
      if (!isFormulaIdentifier(edge.id) || edgeIds.has(edge.id) || !['assembly', 'hem', 'fold', 'outline'].includes(edge.role) ||
        (edge.controls !== undefined && ![1, 2].includes(edge.controls.length)) ||
        (edge.role === 'fold' && (edge.controls || edge.allowance))) fail('Edge identifiers or fold rules are invalid.', edge.id);
      edgeIds.add(edge.id);
      pointRef(edge.to);
      edge.controls?.forEach(pointRef);
      if (edge.allowance !== undefined) ref(edge.allowance);
    }
    if (piece.edges.filter((edge) => edge.role === 'fold').length > 1) fail('A piece can use a single straight fold.', piece.id);
    const end = piece.edges[piece.edges.length - 1]!.to;
    if (end[0] !== piece.start[0] || end[1] !== piece.start[1]) fail('Piece topology must close at its declared start vertex.', piece.id);
    for (const notch of piece.notches ?? []) {
      if (!edgeIds.has(notch.edge) || !(notch.at > 0 && notch.at < 1) || ![1, 2].includes(notch.count)) fail('Notch reference or position is invalid.', piece.id);
    }
    const dartIds = new Set<string>();
    for (const dart of piece.darts ?? []) {
      if (!isFormulaIdentifier(dart.id) || dartIds.has(dart.id)) fail('Dart identifiers must be unique.', piece.id);
      dartIds.add(dart.id);
      pointRef(dart.apex);
      dart.legs.forEach(pointRef);
    }
  }
  const seamIds = new Set<string>();
  for (const seam of template.seams) {
    if (!isFormulaIdentifier(seam.id) || seamIds.has(seam.id) || !Number.isFinite(seam.differenceMm) ||
      !(seam.toleranceMm >= 0.04 && seam.toleranceMm <= 50) ||
      [seam.first, seam.second].some(([piece, edge]) => !pieces.get(piece)?.edges.some((candidate) => candidate.id === edge && candidate.role === 'assembly'))) {
      fail('Seam references or tolerance are invalid.', seam.id);
    }
    seamIds.add(seam.id);
  }
  for (const constraint of template.constraints ?? []) ref(constraint.check);

  return {
    createSession() {
      const session = graph.createSession();
      return {
        generate(input: PatternInput): PatternGeneration {
          for (const key of Object.keys(input.measurements)) {
            if (!measurementIds.has(key)) throw new CadError('INVALID_INPUT', 'Unexpected measurement.', key);
          }
          for (const key of Object.keys(input.parameters)) {
            if (!parameterIds.has(key)) throw new CadError('INVALID_INPUT', 'Unexpected parameter.', key);
          }
          const measurements: Record<string, NormalizedMeasurement> = Object.create(null);
          const values = Object.fromEntries(template.measurements.map((field) => {
            const entry = input.measurements[field.id];
            if (!entry) return [field.id, checkedRange(field, undefined)];
            const normalized = normalizeMeasurement(entry);
            measurements[field.id] = normalized;
            return [field.id, checkedRange(field, normalized.mm)];
          }));
          const parameters = Object.fromEntries(template.parameters.map((field) =>
            [field.id, checkedRange(field, input.parameters[field.id])]));
          const evaluation = session.evaluate({ ...values, ...parameters });
          const overrides = validateOverrides(input.overrides ?? [], pieces);
          const issues: CadIssue[] = [];
          for (const constraint of template.constraints ?? []) {
            if (evaluation.values[constraint.check] === 0) {
              issues.push({ code: 'TEMPLATE_CONSTRAINT', severity: 'blocking', message: constraint.message, entityId: constraint.check });
            }
          }
          const built: PatternPiece[] = [];
          for (const piece of template.pieces) {
            try {
              built.push(generatePiece(piece, evaluation.values, overrides.filter((entry) => entry.pieceId === piece.id), issues));
            } catch (error) {
              if (!(error instanceof CadError)) throw error;
              issues.push({ code: error.code, severity: 'blocking', message: error.message, entityId: piece.id });
            }
          }
          for (const seam of template.seams) {
            const length = ([piece, edge]: readonly [string, string]) => built.find((item) => item.id === piece)?.edges.find((item) => item.id === edge)?.lengthMm;
            const first = length(seam.first), second = length(seam.second);
            if (first === undefined || second === undefined) continue;
            const discrepancy = first - second - seam.differenceMm;
            if (Math.abs(discrepancy) > seam.toleranceMm) {
              issues.push({ code: 'SEAM_MISMATCH', severity: 'blocking', entityId: seam.id,
                message: `Matching seam length differs from the allowed balance by ${Math.abs(discrepancy).toFixed(2)} mm.` });
            }
          }
          if (overrides.length) issues.push({ code: 'MANUAL_REVIEW', severity: 'warning', message: 'Manual control-point adjustments require review.' });
          const geometryValid = issues.every((issue) => issue.severity !== 'blocking');
          return {
            measurements, parameters, overrides, recalculated: evaluation.recalculated,
            document: {
              schemaVersion: 1, unit: 'mm', engineVersion: CAD_ENGINE_VERSION,
              template: { id: template.id, version: template.version, name: template.name, purpose: template.purpose, review: template.review },
              pieces: built, issues, geometryValid,
              // Authorization and approval evidence belong to the backend governance boundary.
              productionEligible: false,
            },
          };
        },
      };
    },
  };
}

function validateOverrides(overrides: readonly PatternOverride[], pieces: ReadonlyMap<string, PieceDefinition>): PatternOverride[] {
  if (overrides.length > 32) throw new CadError('RESOURCE_LIMIT', 'Manual override limit exceeded.');
  const used = new Set<string>();
  return overrides.map((override) => {
    const edge = pieces.get(override.pieceId)?.edges.find((entry) => entry.id === override.edgeId);
    const key = [override.pieceId, override.edgeId, override.control].join('/');
    if (!edge?.controls?.[override.control] || ![0, 1].includes(override.control) || used.has(key)) {
      throw new CadError('INVALID_INPUT', 'Override must identify one unique Bézier control point.', override.edgeId);
    }
    used.add(key);
    return { ...override, point: quantizePoint(override.point) };
  });
}

function generatePiece(
  definition: PieceDefinition, values: Readonly<Record<string, number>>, overrides: readonly PatternOverride[], issues: CadIssue[],
): PatternPiece {
  const point = ([x, y]: SourcePoint) => quantizePoint({ x: values[x]!, y: values[y]! });
  let start = point(definition.start);
  const edges: PatternEdge[] = definition.edges.map((edge) => {
    const end = point(edge.to);
    const controls = edge.controls?.map(point);
    for (const override of overrides) {
      if (override.edgeId === edge.id) controls![override.control] = override.point;
    }
    const curve: Curve = controls?.length === 2
      ? { kind: 'cubic', start, end, control1: controls[0]!, control2: controls[1]! }
      : controls?.length === 1 ? { kind: 'quadratic', start, end, control: controls[0]! } : line(start, end);
    start = end;
    return { id: edge.id, role: edge.role, curve, allowanceMm: edge.allowance ? values[edge.allowance]! : 0, lengthMm: curveLength(curve) };
  });
  const sewing = flattenContour(edges.map(({ curve }) => curve));
  assertSimplePolygon(sewing);
  const allowanceSamples = edges.flatMap(({ curve, allowanceMm }) =>
    flattenCurve(curve).slice(1).map(() => allowanceMm));
  let cutLine: Polygon | null = null;
  try {
    if (allowanceSamples.some((amount) => amount < 0 || amount > 100)) throw new CadError('INVALID_OFFSET', 'Allowance must be between 0 and 100 mm.');
    cutLine = offsetPolygon(sewing, allowanceSamples);
  } catch (error) {
    if (!(error instanceof CadError)) throw error;
    issues.push({ code: error.code, message: error.message, severity: 'blocking', entityId: definition.id });
  }
  const grainline = line(point(definition.grainline[0]), point(definition.grainline[1]));
  const midpoint = { x: (grainline.start.x + grainline.end.x) / 2, y: (grainline.start.y + grainline.end.y) / 2 };
  if ([grainline.start, midpoint, grainline.end].some((entry) => locatePoint(entry, sewing) !== 'inside') ||
    distance(grainline.start, grainline.end) < 1) {
    issues.push({ code: 'INVALID_GRAINLINE', severity: 'blocking', message: 'Grainline must sit inside the piece and show a usable direction.', entityId: definition.id });
  }
  return {
    id: definition.id, name: definition.name, edges, cutLine, grainline,
    bounds: bounds(cutLine ?? sewing), areaMm2: Math.abs(signedArea(cutLine ?? sewing)),
    material: definition.material, cutQuantity: definition.cutQuantity, rotation: definition.rotation, mirrorPair: definition.mirrorPair ?? false,
    notches: (definition.notches ?? []).map((spec) => ({ ...spec,
      point: evaluateCurve(edges.find(({ id }) => id === spec.edge)!.curve, spec.at) })),
    darts: (definition.darts ?? []).map(({ id, apex, legs }) => {
      const a = point(legs[0]), b = point(legs[1]);
      return { id, apex: point(apex), legs: [a, b], intakeMm: distance(a, b) };
    }),
  };
}
