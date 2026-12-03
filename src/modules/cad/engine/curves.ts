import { CadError } from './errors.js';
import {
  CURVE_TOLERANCE_MM, EPSILON_MM, add, bounds, distance, interpolate, intersectSegments,
  line, multiply, nearestOnSegment, subtract,
  type Bezier, type Bounds, type ClosedContour, type Curve, type Point2D, type Vector2D,
} from './geometry.js';

const MAX_SUBDIVISION = 20;
const MAX_CURVE_SEGMENTS = 2_048;

function checkTolerance(tolerance: number): void {
  if (!Number.isFinite(tolerance) || tolerance < EPSILON_MM) {
    throw new CadError('INVALID_GEOMETRY', 'A positive curve tolerance is required.');
  }
}

export function evaluateCurve(curve: Curve, t: number): Point2D {
  if (!(t >= 0 && t <= 1)) throw new CadError('INVALID_GEOMETRY', 'Curve parameter must be between zero and one.');
  if (curve.kind === 'arc') {
    const angle = curve.startAngle + curve.sweep * t;
    return add(curve.center, { x: curve.radius * Math.cos(angle), y: curve.radius * Math.sin(angle) });
  }
  return splitCurve(curve, t)[0].end;
}

export function splitCurve<T extends Curve>(curve: T, t: number): readonly [T, T];
export function splitCurve(curve: Curve, t: number): readonly [Curve, Curve] {
  if (!(t >= 0 && t <= 1)) throw new CadError('INVALID_GEOMETRY', 'Curve parameter must be between zero and one.');
  if (curve.kind === 'arc') {
    return [{ ...curve, sweep: curve.sweep * t },
      { ...curve, startAngle: curve.startAngle + curve.sweep * t, sweep: curve.sweep * (1 - t) }];
  }
  const { start, end } = curve;
  if (curve.kind === 'line') {
    const pivot = interpolate(start, end, t);
    return [line(start, pivot), line(pivot, end)];
  }
  if (curve.kind === 'quadratic') {
    const left = interpolate(start, curve.control, t);
    const right = interpolate(curve.control, end, t);
    const pivot = interpolate(left, right, t);
    return [{ kind: 'quadratic', start, control: left, end: pivot },
      { kind: 'quadratic', start: pivot, control: right, end }];
  }
  const left = interpolate(start, curve.control1, t);
  const center = interpolate(curve.control1, curve.control2, t);
  const right = interpolate(curve.control2, end, t);
  const leftMid = interpolate(left, center, t);
  const rightMid = interpolate(center, right, t);
  const pivot = interpolate(leftMid, rightMid, t);
  return [{ kind: 'cubic', start, control1: left, control2: leftMid, end: pivot },
    { kind: 'cubic', start: pivot, control1: rightMid, control2: right, end }];
}

export function curveDerivative(curve: Curve, t: number): Vector2D {
  if (!(t >= 0 && t <= 1)) throw new CadError('INVALID_GEOMETRY', 'Curve parameter must be between zero and one.');
  if (curve.kind === 'arc') {
    const angle = curve.startAngle + t * curve.sweep;
    return multiply({ x: -Math.sin(angle), y: Math.cos(angle) }, curve.radius * curve.sweep);
  }
  if (curve.kind === 'line') return subtract(curve.end, curve.start);
  if (curve.kind === 'quadratic') {
    return multiply(interpolate(subtract(curve.control, curve.start), subtract(curve.end, curve.control), t), 2);
  }
  return multiply(evaluateCurve({
    kind: 'quadratic',
    start: subtract(curve.control1, curve.start),
    control: subtract(curve.control2, curve.control1),
    end: subtract(curve.end, curve.control2),
  }, t), 3);
}

export function reverseCurve(curve: Curve): Curve {
  if (curve.kind === 'arc') return { ...curve, startAngle: curve.startAngle + curve.sweep, sweep: -curve.sweep };
  if (curve.kind === 'cubic') {
    return { ...curve, start: curve.end, end: curve.start, control1: curve.control2, control2: curve.control1 };
  }
  return { ...curve, start: curve.end, end: curve.start };
}

function controls(curve: Bezier): readonly Point2D[] {
  return curve.kind === 'quadratic' ? [curve.control] : [curve.control1, curve.control2];
}

export function curveLength(curve: Curve, tolerance = CURVE_TOLERANCE_MM): number {
  checkTolerance(tolerance);
  if (curve.kind === 'arc') {
    checkArc(curve);
    return Math.abs(curve.sweep) * curve.radius;
  }
  if (curve.kind === 'line') return distance(curve.start, curve.end);
  let visited = 0;
  function length(segment: Bezier, error: number, depth: number): number {
    const points = [segment.start, ...controls(segment), segment.end];
    const lower = distance(segment.start, segment.end);
    const upper = points.slice(1).reduce((sum, point, index) => sum + distance(points[index]!, point), 0);
    if (upper - lower <= 2 * error) return (lower + upper) / 2;
    if (++visited >= MAX_CURVE_SEGMENTS || depth >= MAX_SUBDIVISION) {
      throw new CadError('RESOURCE_LIMIT', 'Curve length could not be resolved within the subdivision budget.');
    }
    const [left, right] = splitCurve(segment, 0.5);
    return length(left, error / 2, depth + 1) + length(right, error / 2, depth + 1);
  }
  return length(curve, tolerance, 0);
}

interface CurveSample { readonly point: Point2D; readonly t: number }

function checkArc(curve: Extract<Curve, { kind: 'arc' }>): void {
  if (!Number.isFinite(curve.radius) || curve.radius <= EPSILON_MM ||
    !Number.isFinite(curve.startAngle) || !Number.isFinite(curve.sweep) || Math.abs(curve.sweep) > 2 * Math.PI) {
    throw new CadError('INVALID_GEOMETRY', 'An arc requires a positive radius and a sweep within a single turn.');
  }
}

function sampleCurve(curve: Curve, tolerance: number): CurveSample[] {
  checkTolerance(tolerance);
  if (curve.kind === 'arc') {
    checkArc(curve);
    const step = Math.min(Math.PI / 2, 2 * Math.acos(Math.max(-1, 1 - tolerance / curve.radius)));
    const count = Math.max(1, Math.ceil(Math.abs(curve.sweep) / step));
    if (!(count <= MAX_CURVE_SEGMENTS)) throw new CadError('RESOURCE_LIMIT', 'Arc sampling exceeds the segment limit.');
    return Array.from({ length: count + 1 }, (_, i) => ({ point: evaluateCurve(curve, i / count), t: i / count }));
  }
  const samples: CurveSample[] = [{ point: curve.start, t: 0 }];
  if (curve.kind === 'line') return [...samples, { point: curve.end, t: 1 }];
  function append(segment: Bezier, t0: number, t1: number, depth: number): void {
    if (samples.length > MAX_CURVE_SEGMENTS || depth > MAX_SUBDIVISION) {
      throw new CadError('RESOURCE_LIMIT', 'Curve flattening exceeds the segment limit.');
    }
    const chord = line(segment.start, segment.end);
    const points = controls(segment);
    const polygon = [segment.start, ...points, segment.end];
    const controlLength = polygon.slice(1).reduce((sum, point, i) => sum + distance(polygon[i]!, point), 0);
    if (controlLength - distance(segment.start, segment.end) <= 2 * tolerance &&
      points.every((point) => distance(point, nearestOnSegment(point, chord)) <= tolerance)) {
      samples.push({ point: segment.end, t: t1 });
      return;
    }
    const [left, right] = splitCurve(segment, 0.5);
    const middle = (t0 + t1) / 2;
    append(left, t0, middle, depth + 1);
    append(right, middle, t1, depth + 1);
  }
  append(curve, 0, 1, 0);
  return samples;
}

export const flattenCurve = (curve: Curve, tolerance = CURVE_TOLERANCE_MM): readonly Point2D[] =>
  sampleCurve(curve, tolerance).map(({ point }) => point);

export function flattenContour(contour: ClosedContour, tolerance = CURVE_TOLERANCE_MM): readonly Point2D[] {
  if (!contour.length || contour.length > 128) throw new CadError('INVALID_GEOMETRY', 'A contour requires 1 to 128 edges.');
  const starts = contour.map((curve) => evaluateCurve(curve, 0));
  return contour.flatMap((curve, index) => {
    const points = flattenCurve(curve, tolerance);
    if (distance(points[points.length - 1]!, starts[(index + 1) % starts.length]!) > EPSILON_MM) {
      throw new CadError('INVALID_GEOMETRY', 'Contour edges must join in order and close.');
    }
    return points.slice(0, -1);
  });
}

export function nearestOnCurve(point: Point2D, curve: Curve, tolerance = CURVE_TOLERANCE_MM): Point2D {
  const samples = sampleCurve(curve, tolerance);
  let nearest = samples[0]!.point;
  for (let i = 1; i < samples.length; i++) {
    const a = samples[i - 1]!, b = samples[i]!;
    const chord = line(a.point, b.point);
    const approximation = nearestOnSegment(point, chord);
    if (distance(point, approximation) > distance(point, nearest) + tolerance) continue;
    // Chord parameter and Bézier parameter can differ even on collinear curves.
    let low = a.t, high = b.t;
    for (let step = 0; step < 22; step++) {
      const left = (2 * low + high) / 3, right = (low + 2 * high) / 3;
      if (distance(point, evaluateCurve(curve, left)) < distance(point, evaluateCurve(curve, right))) high = right;
      else low = left;
    }
    const candidate = evaluateCurve(curve, (low + high) / 2);
    for (const probe of [candidate, b.point]) {
      if (distance(point, probe) < distance(point, nearest)) nearest = probe;
    }
  }
  return nearest;
}

/** Returns transverse crossings of flattened chords. Tangent contacts and coincidence require a specialized solver. */
export function approximateCurveIntersections(a: Curve, b: Curve, tolerance = CURVE_TOLERANCE_MM): readonly Point2D[] {
  const ap = flattenCurve(a, tolerance), bp = flattenCurve(b, tolerance);
  if (ap.length * bp.length > 250_000) throw new CadError('RESOURCE_LIMIT', 'Curve intersection exceeds the comparison budget.');
  const hits: Point2D[] = [];
  for (let i = 1; i < ap.length; i++) {
    for (let j = 1; j < bp.length; j++) {
      const hit = intersectSegments(line(ap[i - 1]!, ap[i]!), line(bp[j - 1]!, bp[j]!));
      if (hit.kind === 'overlap') throw new CadError('INVALID_GEOMETRY', 'Coincident curve spans have no isolated intersection.');
      if (hit.kind === 'point' && !hits.some((point) => distance(point, hit.point) <= tolerance)) hits.push(hit.point);
    }
  }
  return hits;
}

/** Conservative axis bounds for a flattened curve, padded by its chord-error budget. */
export function curveBounds(curve: Curve, tolerance = CURVE_TOLERANCE_MM): Bounds {
  const box = bounds(flattenCurve(curve, tolerance));
  if (curve.kind === 'line') return box;
  return { minX: box.minX - tolerance, minY: box.minY - tolerance, maxX: box.maxX + tolerance, maxY: box.maxY + tolerance };
}
