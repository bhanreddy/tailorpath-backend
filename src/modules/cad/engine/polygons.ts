import { CadError } from './errors.js';
import {
  EPSILON_MM, MAX_COORDINATE_MM, MAX_POLYGON_VERTICES, add, bounds, cross, distance, dot,
  intersectLines, intersectSegments, interpolate, line, magnitude, multiply, nearestOnSegment,
  normalize, perpendicular, quantizePoint, subtract, type Point2D, type Polygon,
} from './geometry.js';

export function polygonEdges(polygon: Polygon) {
  return polygon.map((start, index) => line(start, polygon[(index + 1) % polygon.length]!));
}

export function signedArea(polygon: Polygon): number {
  if (polygon.length < 3) return 0;
  const origin = polygon[0]!;
  return polygon.reduce((sum, point, i) =>
    sum + cross(subtract(point, origin), subtract(polygon[(i + 1) % polygon.length]!, origin)), 0) / 2;
}

function signedDistance(point: Point2D, a: Point2D, b: Point2D): number {
  const edge = subtract(b, a);
  return cross(edge, subtract(point, a)) / magnitude(edge);
}

export function assertSimplePolygon(polygon: Polygon): void {
  if (polygon.length < 3) throw new CadError('DEGENERATE_GEOMETRY', 'A polygon needs at least three vertices.');
  if (polygon.length > MAX_POLYGON_VERTICES) throw new CadError('RESOURCE_LIMIT', 'Polygon vertex limit exceeded.');
  for (const point of polygon) {
    if (!(Math.abs(point.x) <= MAX_COORDINATE_MM && Math.abs(point.y) <= MAX_COORDINATE_MM)) {
      throw new CadError('INVALID_GEOMETRY', 'Polygon vertices must be finite and within the world extent.');
    }
  }
  const edges = polygonEdges(polygon);
  for (let i = 0; i < edges.length; i++) {
    const edge = edges[i]!;
    if (distance(edge.start, edge.end) <= EPSILON_MM) {
      throw new CadError('DEGENERATE_GEOMETRY', 'Polygon has a zero-length edge or consecutive duplicate vertices.');
    }
    for (let j = i + 1; j < edges.length; j++) {
      const hit = intersectSegments(edge, edges[j]!);
      const adjacent = j === i + 1 || (i === 0 && j === edges.length - 1);
      if (hit.kind !== 'none' && (!adjacent || hit.kind === 'overlap')) {
        throw new CadError('SELF_INTERSECTION', 'Polygon edges cross, touch a non-adjacent edge, or double back.');
      }
    }
  }
  if (Math.abs(signedArea(polygon)) <= EPSILON_MM ** 2) {
    throw new CadError('DEGENERATE_GEOMETRY', 'Polygon has zero area.');
  }
}

export function locatePoint(point: Point2D, polygon: Polygon): 'inside' | 'outside' | 'boundary' {
  let inside = false;
  for (const edge of polygonEdges(polygon)) {
    if (distance(point, nearestOnSegment(point, edge)) <= EPSILON_MM) return 'boundary';
    const { start: a, end: b } = edge;
    if ((a.y > point.y) !== (b.y > point.y) && point.x < a.x + (b.x - a.x) * (point.y - a.y) / (b.y - a.y)) {
      inside = !inside;
    }
  }
  return inside ? 'inside' : 'outside';
}

/** Minimum boundary distance, or zero for intersecting/touching/contained polygons. */
export function polygonDistance(a: Polygon, b: Polygon): number {
  if (locatePoint(a[0]!, b) !== 'outside' || locatePoint(b[0]!, a) !== 'outside') return 0;
  let closest = Infinity;
  for (const first of polygonEdges(a)) {
    for (const second of polygonEdges(b)) {
      if (intersectSegments(first, second).kind !== 'none') return 0;
      closest = Math.min(closest,
        distance(first.start, nearestOnSegment(first.start, second)),
        distance(first.end, nearestOnSegment(first.end, second)),
        distance(second.start, nearestOnSegment(second.start, first)),
        distance(second.end, nearestOnSegment(second.end, first)));
    }
  }
  return closest;
}

export function polygonContains(outer: Polygon, inner: Polygon): boolean {
  const shell = polygonEdges(outer);
  for (const edge of polygonEdges(inner)) {
    if (locatePoint(edge.start, outer) === 'outside') return false;
    const direction = subtract(edge.end, edge.start);
    const denominator = dot(direction, direction);
    const cuts = [0, 1];
    for (const boundary of shell) {
      const hit = intersectSegments(edge, boundary);
      const points = hit.kind === 'point' ? [hit.point] : hit.kind === 'overlap' ? [hit.segment.start, hit.segment.end] : [];
      for (const point of points) cuts.push(Math.max(0, Math.min(1, dot(subtract(point, edge.start), direction) / denominator)));
    }
    cuts.sort((a, b) => a - b);
    if (cuts.slice(1).some((t, i) => locatePoint(interpolate(edge.start, edge.end, (cuts[i]! + t) / 2), outer) === 'outside')) return false;
  }
  return true;
}

function triangles(polygon: Polygon): Polygon[] {
  const vertices = signedArea(polygon) > 0 ? [...polygon] : [...polygon].reverse();
  const result: Polygon[] = [];
  while (vertices.length > 3) {
    let removed = false;
    for (let i = 0; i < vertices.length; i++) {
      const a = vertices[(i + vertices.length - 1) % vertices.length]!;
      const b = vertices[i]!;
      const c = vertices[(i + 1) % vertices.length]!;
      const turn = signedDistance(c, a, b);
      if (Math.abs(turn) <= EPSILON_MM) {
        vertices.splice(i, 1);
        removed = true;
        break;
      }
      if (turn < 0 || vertices.some((p) => p !== a && p !== b && p !== c &&
        [signedDistance(p, a, b), signedDistance(p, b, c), signedDistance(p, c, a)].every((side) => side >= -EPSILON_MM))) continue;
      result.push([a, b, c]);
      vertices.splice(i, 1);
      removed = true;
      break;
    }
    if (!removed) throw new CadError('DEGENERATE_GEOMETRY', 'Polygon decomposition did not converge.');
  }
  result.push(vertices);
  return result;
}

function clipConvex(subject: Polygon, clip: Polygon): Polygon {
  let output = [...subject];
  for (const { start: a, end: b } of polygonEdges(clip)) {
    const input = output;
    output = [];
    for (const { start, end } of polygonEdges(input)) {
      const startSide = signedDistance(start, a, b);
      const endSide = signedDistance(end, a, b);
      if ((startSide < 0) !== (endSide < 0)) {
        output.push(interpolate(start, end, startSide / (startSide - endSide)));
      }
      if (endSide >= 0) output.push(end);
    }
    if (output.length < 3) return [];
  }
  return output.filter((point, i) => distance(point, output[(i + output.length - 1) % output.length]!) > EPSILON_MM);
}

/** Positive-area intersection as a non-overlapping partition of convex cells without stitched boundaries or holes. */
export function clipPolygons(a: Polygon, b: Polygon): readonly Polygon[] {
  assertSimplePolygon(a);
  assertSimplePolygon(b);
  if (a.length * b.length > 65_536) throw new CadError('RESOURCE_LIMIT', 'Polygon clipping exceeds the comparison budget.');
  const result: Polygon[] = [];
  const right = triangles(b).map((triangle) => ({ triangle, box: bounds(triangle) }));
  for (const triangle of triangles(a)) {
    const box = bounds(triangle);
    for (const candidate of right) {
      const other = candidate.box;
      if (box.maxX <= other.minX || box.minX >= other.maxX || box.maxY <= other.minY || box.minY >= other.maxY) continue;
      const cell = clipConvex(triangle, candidate.triangle);
      if (Math.abs(signedArea(cell)) > EPSILON_MM ** 2) result.push(cell);
    }
  }
  return result;
}

export function offsetPolygon(polygon: Polygon, allowances: readonly number[], miterLimit = 4): Polygon {
  assertSimplePolygon(polygon);
  if (allowances.length !== polygon.length || allowances.some((amount) => !(amount >= 0 && amount <= 100)) ||
    !(miterLimit >= 1 && miterLimit <= 20)) throw new CadError('INVALID_OFFSET', 'Each edge needs a valid allowance from 0 to 100 mm.');
  if (allowances.every((amount) => amount === 0)) return polygon;
  const inwardSign = Math.sign(signedArea(polygon));
  const shifted = polygonEdges(polygon).map((edge, i) => {
    const direction = normalize(subtract(edge.end, edge.start));
    const offset = multiply(perpendicular(direction), -inwardSign * allowances[i]!);
    return { start: add(edge.start, offset), end: add(edge.end, offset), direction };
  });
  const raw = polygon.flatMap((vertex, i) => {
    const prev = (i + polygon.length - 1) % polygon.length;
    const a = shifted[prev]!, b = shifted[i]!;
    const hit = intersectLines({ point: a.start, direction: a.direction }, { point: b.start, direction: b.direction });
    if (hit.kind === 'collinear') return [a.end];
    const limit = Math.max(allowances[prev]!, allowances[i]!) * miterLimit + EPSILON_MM;
    if (hit.kind === 'point' && distance(vertex, hit.point) <= limit) return [hit.point];
    return [a.end, b.start];
  }).map(quantizePoint);
  const result = raw.filter((point, i) => distance(point, raw[(i + raw.length - 1) % raw.length]!) > EPSILON_MM);
  try {
    assertSimplePolygon(result);
    // Quantization can move a nominally zero-allowance edge inward by half a tick.
    if (Math.sign(signedArea(result)) !== inwardSign || polygon.some((point) =>
      locatePoint(point, result) === 'outside' && polygonEdges(result).every((edge) =>
        distance(point, nearestOnSegment(point, edge)) > 0.001))) {
      throw new CadError('INVALID_OFFSET', 'The offset excludes part of the sewing contour.');
    }
  } catch (cause) {
    if (!(cause instanceof CadError)) throw cause;
    throw new CadError('INVALID_OFFSET', 'The allowance produces a collapsed, intersecting or inverted cut contour.');
  }
  return result;
}
