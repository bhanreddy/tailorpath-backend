import { CadError } from './errors.js';

export interface Point2D { readonly x: number; readonly y: number }
export type Vector2D = Point2D;
export interface LineSegment { readonly kind: 'line'; readonly start: Point2D; readonly end: Point2D }
export interface ConstructionLine { readonly point: Point2D; readonly direction: Vector2D }
export interface Circle { readonly center: Point2D; readonly radius: number }
export interface Arc extends Circle {
  readonly kind: 'arc';
  readonly startAngle: number;
  readonly sweep: number;
}
export interface QuadraticBezier {
  readonly kind: 'quadratic'; readonly start: Point2D; readonly control: Point2D; readonly end: Point2D;
}
export interface CubicBezier {
  readonly kind: 'cubic'; readonly start: Point2D; readonly control1: Point2D;
  readonly control2: Point2D; readonly end: Point2D;
}
export type Bezier = QuadraticBezier | CubicBezier;
export type Curve = LineSegment | Bezier | Arc;
export type Polyline = readonly Point2D[];
export type Polygon = readonly Point2D[];
export type ClosedContour = readonly Curve[];
export type CompoundPath = readonly ClosedContour[];
export interface Bounds { readonly minX: number; readonly minY: number; readonly maxX: number; readonly maxY: number }
/** Maps (x,y) to (ax + cy + tx, bx + dy + ty). */
export type Affine = readonly [number, number, number, number, number, number];

export const EPSILON_MM = 1e-7;
export const ANGULAR_EPSILON = 1e-12;
export const QUANTUM_MM = 0.001;
export const CURVE_TOLERANCE_MM = 0.02;
export const MAX_COORDINATE_MM = 300_000;
export const MAX_POLYGON_VERTICES = 512;

export const add = (a: Point2D, b: Vector2D): Point2D => ({ x: a.x + b.x, y: a.y + b.y });
export const subtract = (a: Point2D, b: Point2D): Vector2D => ({ x: a.x - b.x, y: a.y - b.y });
export const multiply = (v: Vector2D, scalar: number): Vector2D => ({ x: v.x * scalar, y: v.y * scalar });
export const magnitude = (v: Vector2D): number => Math.hypot(v.x, v.y);
export const distance = (a: Point2D, b: Point2D): number => magnitude(subtract(a, b));
export const dot = (a: Vector2D, b: Vector2D): number => a.x * b.x + a.y * b.y;
export const cross = (a: Vector2D, b: Vector2D): number => a.x * b.y - a.y * b.x;
export const perpendicular = (v: Vector2D): Vector2D => ({ x: -v.y, y: v.x });
export const interpolate = (a: Point2D, b: Point2D, t: number): Point2D => add(a, multiply(subtract(b, a), t));
export const midpoint = (a: Point2D, b: Point2D): Point2D => interpolate(a, b, 0.5);
export const line = (start: Point2D, end: Point2D): LineSegment => ({ kind: 'line', start, end });
export const parallelThrough = (reference: ConstructionLine, point: Point2D): ConstructionLine =>
  ({ point, direction: normalize(reference.direction) });
export const perpendicularThrough = (reference: ConstructionLine, point: Point2D): ConstructionLine =>
  ({ point, direction: perpendicular(normalize(reference.direction)) });

export function quantize(value: number): number {
  if (!Number.isFinite(value) || Math.abs(value) > MAX_COORDINATE_MM) {
    throw new CadError('INVALID_GEOMETRY', 'The coordinate is outside the supported world extent.');
  }
  const ticks = Math.sign(value) * Math.round(Math.abs(value) * 1_000);
  return ticks === 0 ? 0 : ticks / 1_000;
}

export const quantizePoint = (point: Point2D): Point2D => ({ x: quantize(point.x), y: quantize(point.y) });

export function normalize(v: Vector2D): Vector2D {
  const length = magnitude(v);
  if (!Number.isFinite(length) || length <= EPSILON_MM) {
    throw new CadError('DEGENERATE_GEOMETRY', 'A direction requires a finite nonzero vector.');
  }
  return multiply(v, 1 / length);
}

export function signedAngle(a: Vector2D, b: Vector2D): number {
  const from = normalize(a);
  const to = normalize(b);
  return Math.atan2(cross(from, to), dot(from, to));
}

export function project(point: Point2D, onto: ConstructionLine): Point2D {
  const direction = normalize(onto.direction);
  return add(onto.point, multiply(direction, dot(subtract(point, onto.point), direction)));
}

export function nearestOnSegment(point: Point2D, segment: LineSegment): Point2D {
  const delta = subtract(segment.end, segment.start);
  const squared = dot(delta, delta);
  if (squared <= EPSILON_MM ** 2) return segment.start;
  return interpolate(segment.start, segment.end, Math.max(0, Math.min(1, dot(subtract(point, segment.start), delta) / squared)));
}

export type LineIntersection =
  | { readonly kind: 'point'; readonly point: Point2D }
  | { readonly kind: 'parallel' | 'collinear' };

export function intersectLines(first: ConstructionLine, second: ConstructionLine): LineIntersection {
  const a = normalize(first.direction);
  const b = normalize(second.direction);
  const displacement = subtract(second.point, first.point);
  const determinant = cross(a, b);
  if (Math.abs(determinant) <= ANGULAR_EPSILON) {
    return { kind: Math.abs(cross(displacement, a)) <= EPSILON_MM ? 'collinear' : 'parallel' };
  }
  return { kind: 'point', point: add(first.point, multiply(a, cross(displacement, b) / determinant)) };
}

export type SegmentIntersection =
  | { readonly kind: 'none' }
  | { readonly kind: 'point'; readonly point: Point2D }
  | { readonly kind: 'overlap'; readonly segment: LineSegment };

export function intersectSegments(a: LineSegment, b: LineSegment): SegmentIntersection {
  const u = subtract(a.end, a.start);
  const v = subtract(b.end, b.start);
  const length = magnitude(u);
  if (length <= EPSILON_MM) {
    return distance(a.start, nearestOnSegment(a.start, b)) <= EPSILON_MM
      ? { kind: 'point', point: a.start } : { kind: 'none' };
  }
  if (magnitude(v) <= EPSILON_MM) return intersectSegments(b, a);
  const intersection = intersectLines({ point: a.start, direction: u }, { point: b.start, direction: v });
  if (intersection.kind === 'parallel') return { kind: 'none' };
  if (intersection.kind === 'point') {
    const { point } = intersection;
    return distance(point, nearestOnSegment(point, a)) <= EPSILON_MM &&
      distance(point, nearestOnSegment(point, b)) <= EPSILON_MM ? intersection : { kind: 'none' };
  }
  const direction = multiply(u, 1 / length);
  const from = dot(subtract(b.start, a.start), direction);
  const to = dot(subtract(b.end, a.start), direction);
  const low = Math.max(0, Math.min(from, to));
  const high = Math.min(length, Math.max(from, to));
  if (high < low - EPSILON_MM) return { kind: 'none' };
  const start = add(a.start, multiply(direction, low));
  return high - low <= EPSILON_MM ? { kind: 'point', point: start }
    : { kind: 'overlap', segment: line(start, add(a.start, multiply(direction, high))) };
}

export function bounds(points: readonly Point2D[]): Bounds {
  if (!points.length) throw new CadError('DEGENERATE_GEOMETRY', 'Bounds require at least one point.');
  let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
  for (const { x, y } of points) {
    if (!Number.isFinite(x) || !Number.isFinite(y)) throw new CadError('INVALID_GEOMETRY', 'Bounds require finite coordinates.');
    minX = Math.min(x, minX); minY = Math.min(y, minY); maxX = Math.max(x, maxX); maxY = Math.max(y, maxY);
  }
  return { minX, minY, maxX, maxY };
}

export const applyAffine = ([a, b, c, d, tx, ty]: Affine, p: Point2D): Point2D =>
  ({ x: a * p.x + c * p.y + tx, y: b * p.x + d * p.y + ty });

/** Apply inner first, then outer. */
export function compose(outer: Affine, inner: Affine): Affine {
  const [a, b, c, d] = outer;
  const [e, f, g, h, x, y] = inner;
  const origin = applyAffine(outer, { x, y });
  return [a * e + c * f, b * e + d * f, a * g + c * h, b * g + d * h, origin.x, origin.y];
}

export function invert([a, b, c, d, tx, ty]: Affine): Affine {
  const determinant = a * d - b * c;
  const scale = Math.hypot(a, b) * Math.hypot(c, d);
  if (!Number.isFinite(determinant) || scale === 0 || Math.abs(determinant) <= ANGULAR_EPSILON * scale) {
    throw new CadError('DEGENERATE_GEOMETRY', 'The affine transformation is singular.');
  }
  return [d / determinant, -b / determinant, -c / determinant, a / determinant,
    (c * ty - d * tx) / determinant, (b * tx - a * ty) / determinant];
}

export const translation = (x: number, y: number): Affine => [1, 0, 0, 1, x, y];
export const scaling = (x: number, y: number): Affine => [x, 0, 0, y, 0, 0];

export function rotation(radians: number): Affine {
  const cos = Math.cos(radians);
  const sin = Math.sin(radians);
  return [cos, sin, -sin, cos, 0, 0];
}

export function reflection(axis: ConstructionLine): Affine {
  const { x, y } = normalize(axis.direction);
  const reflected: Affine = [2 * x * x - 1, 2 * x * y, 2 * x * y, 2 * y * y - 1, 0, 0];
  const offset = subtract(axis.point, applyAffine(reflected, axis.point));
  return compose(translation(offset.x, offset.y), reflected);
}
