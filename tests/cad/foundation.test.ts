import { describe, expect, it } from 'vitest';
import {
  CadError, normalizeMeasurement, verifyStudioMeasurement, type MeasurementInput,
  add, applyAffine, assertSimplePolygon, bounds, clipPolygons, compose, distance,
  flattenCurve, flattenContour, intersectLines, intersectSegments, invert, line, locatePoint,
  midpoint, normalize, offsetPolygon, parallelThrough, perpendicularThrough, polygonContains,
  polygonDistance, project, quantize, reflection, rotation, scaling, signedAngle, signedArea,
  translation, curveDerivative, curveLength, evaluateCurve, reverseCurve, splitCurve, nearestOnCurve,
  approximateCurveIntersections, compileFormulas, type Expression, type FormulaDefinition, type Polygon,
} from '../../src/modules/cad/engine/index.js';

const pt = (x: number, y: number) => ({ x, y });
const rect = (x: number, y: number, w: number, h: number): Polygon =>
  [pt(x, y), pt(x + w, y), pt(x + w, y + h), pt(x, y + h)];

function formula(id: string, expression: Expression): FormulaDefinition {
  return { id, expression, purpose: 'Test a formula dependency', source: 'Independent arithmetic fixture' };
}

describe('exact CAD measurement precision', () => {
  it('preserves original strings and normalizes exact equivalent values across units', () => {
    const readings = [{ value: '2 1/2', unit: 'in' }, { value: '6.3500', unit: 'cm' }, { value: '63.5', unit: 'mm' }] as const;
    expect(readings.map(normalizeMeasurement)).toEqual(readings.map((entry) => ({ ...entry, microns: '63500', mm: 63.5 })));
    expect(normalizeMeasurement({ value: '34 1/64', unit: 'in' }).microns).toBe('863996.875');
    expect(normalizeMeasurement({ value: '9999.9999', unit: 'in' }).microns).toBe('253999997.46');
    expect(normalizeMeasurement({ value: '0.0001', unit: 'mm' }).microns).toBe('0.1');
  });

  it('rejects out-of-method input and detects inconsistent Studio snapshots', () => {
    for (const value of ['0', '2 1/3', '1/1', '1/0', '1e3', '2.3\n', '1/2\n']) {
      expect(() => normalizeMeasurement({ value, unit: 'in' })).toThrow(CadError);
    }
    expect(() => normalizeMeasurement({ value: '3', unit: 'ft' } as unknown as MeasurementInput)).toThrow(CadError);
    expect(() => verifyStudioMeasurement({ value: '1', unit: 'in', microns: '25401' })).toThrow(CadError);
    expect(verifyStudioMeasurement({ value: '1', unit: 'in', microns: '25400' }).mm).toBe(25.4);
  });
});

describe('CAD vector and transform invariants', () => {
  it('constructs parallel and perpendicular lines, projects and finds intersections', () => {
    const axis = { point: pt(0, 1), direction: pt(2, 0) };
    expect(parallelThrough(axis, pt(1, 2))).toEqual({ point: pt(1, 2), direction: pt(1, 0) });
    expect(intersectLines(axis, perpendicularThrough(axis, pt(5, 9)))).toEqual({ kind: 'point', point: pt(5, 1) });
    expect(project(pt(5, 9), axis)).toEqual(pt(5, 1));
    expect(midpoint(pt(3, 4), pt(5, 8))).toEqual(pt(4, 6));
    expect(distance(pt(0, 0), pt(3, 4))).toBe(5);
    expect(signedAngle(pt(1, 0), pt(0, 1))).toBe(Math.PI / 2);
    expect(intersectLines(axis, { point: pt(0, 2), direction: pt(1, 1e-13) })).toEqual({ kind: 'parallel' });
    expect(intersectLines(axis, { point: pt(5, 1), direction: pt(-1, 0) })).toEqual({ kind: 'collinear' });
    expect(intersectSegments(line(pt(0, 0), pt(10, 0)), line(pt(5, 0), pt(12, 0))))
      .toEqual({ kind: 'overlap', segment: line(pt(5, 0), pt(10, 0)) });
    expect(intersectSegments(line(pt(5, 0), pt(5, 0)), line(pt(0, 0), pt(10, 0))).kind).toBe('point');
    expect(intersectSegments(line(pt(0, 0), pt(1, 0)), line(pt(2, 0), pt(3, 0))).kind).toBe('none');
    expect(() => normalize(pt(0, 0))).toThrow(CadError);
  });

  it('preserves distances and maps points back under seeded rigid transforms', () => {
    let state = 724;
    const sample = () => ((state = (Math.imul(state, 1_664_525) + 1_013_904_223) >>> 0) / 2 ** 32) * 200 - 100;
    for (let i = 0; i < 100; i++) {
      const a = pt(sample(), sample()), b = pt(sample(), sample());
      const matrix = compose(translation(sample(), sample()), rotation(sample()));
      expect(distance(applyAffine(matrix, a), applyAffine(matrix, b))).toBeCloseTo(distance(a, b), 10);
      expect(distance(applyAffine(invert(matrix), applyAffine(matrix, a)), a)).toBeLessThan(1e-9);
      expect(distance(applyAffine(reflection({ point: a, direction: pt(1, 1) }), a), a)).toBeLessThan(1e-10);
    }
    expect(applyAffine(scaling(2, 3), pt(4, 5))).toEqual(pt(8, 15));
    expect(applyAffine(reflection({ point: pt(2, 0), direction: pt(0, 1) }), pt(3, 2))).toEqual(pt(1, 2));
    expect(() => invert(scaling(0, 1))).toThrow(CadError);
    expect(quantize(-1.2345)).toBe(-1.235);
    expect(Object.is(quantize(-0.0001), -0)).toBe(false);
    expect(bounds([pt(4, -1), pt(2, 3)])).toEqual({ minX: 2, minY: -1, maxX: 4, maxY: 3 });
  });
});

describe('CAD curves and contours', () => {
  const quadratic = { kind: 'quadratic', start: pt(0, 0), control: pt(50, 100), end: pt(100, 0) } as const;
  const cubic = { kind: 'cubic', start: pt(0, 0), control1: pt(0, 20), control2: pt(80, 20), end: pt(80, 0) } as const;
  const arc = { kind: 'arc', center: pt(0, 0), radius: 10, startAngle: 0, sweep: Math.PI / 2 } as const;

  it('evaluates, subdivides and reverses vector curves', () => {
    expect(evaluateCurve(quadratic, 0.5)).toEqual(pt(50, 50));
    expect(curveDerivative(quadratic, 0.5)).toEqual(pt(100, 0));
    const [left, right] = splitCurve(cubic, 0.4);
    expect(distance(evaluateCurve(left, 1), evaluateCurve(right, 0))).toBeLessThan(1e-10);
    expect(distance(evaluateCurve(reverseCurve(cubic), 0.33), evaluateCurve(cubic, 0.67))).toBeLessThan(1e-10);
    expect(curveLength(arc)).toBeCloseTo(5 * Math.PI, 10);
    const analytic = 50 * Math.sqrt(5) + 25 * Math.asinh(2);
    expect(Math.abs(curveLength(quadratic, 0.005) - analytic)).toBeLessThan(0.005);
  });

  it('flattens a curve within its error budget and retains collinear reversal', () => {
    const tolerance = 0.02;
    const points = flattenCurve(quadratic, tolerance);
    for (let i = 0; i <= 100; i++) {
      const point = evaluateCurve(quadratic, i / 100);
      const closest = Math.min(...points.slice(1).map((b, j) => {
        const a = points[j]!;
        const axis = { point: a, direction: add(b, pt(-a.x, -a.y)) };
        const projected = project(point, axis);
        return distance(a, projected) + distance(projected, b) <= distance(a, b) + 1e-8
          ? distance(point, projected) : Math.min(distance(a, point), distance(b, point));
      }));
      expect(closest).toBeLessThanOrEqual(tolerance);
    }
    const reversal = { ...quadratic, control: pt(120, 0), end: pt(40, 0) };
    expect(flattenCurve(reversal).some(({ x }) => x > 65)).toBe(true);
    expect(() => flattenContour([line(pt(0, 0), pt(5, 0))])).toThrow(CadError);
  });

  it('finds nearest points and transverse intersections', () => {
    expect(distance(nearestOnCurve(pt(50, 70), quadratic), pt(50, 50))).toBeLessThan(0.002);
    const hits = approximateCurveIntersections(quadratic, line(pt(0, 37.5), pt(100, 37.5)));
    expect(hits).toEqual([pt(25, 37.5), pt(75, 37.5)]);
  });
});

describe('CAD polygon operations', () => {
  const concave = [pt(0, 0), pt(10, 0), pt(10, 4), pt(4, 4), pt(4, 10), pt(0, 10)];
  it('computes area, location, containment and positive-area clipping', () => {
    expect(signedArea(concave)).toBe(64);
    expect(locatePoint(pt(8, 8), concave)).toBe('outside');
    expect(locatePoint(pt(4, 9), concave)).toBe('boundary');
    expect(polygonContains(concave, rect(1, 2, 2, 7))).toBe(true);
    expect(polygonContains(concave, [pt(8, 2), pt(2, 8), pt(2, 2)])).toBe(false);
    expect(clipPolygons(concave, rect(2, 2, 6, 6)).reduce((sum, cell) => sum + signedArea(cell), 0)).toBeCloseTo(20, 8);
    expect(clipPolygons(rect(0, 0, 5, 5), rect(5, 0, 5, 5))).toEqual([]);
    expect(polygonDistance(rect(0, 0, 5, 5), rect(8, 9, 5, 5))).toBe(5);
  });

  it('detects degeneracy, self-crossing and offset failure', () => {
    expect(() => assertSimplePolygon([pt(0, 0), pt(3, 3), pt(0, 3), pt(3, 0)])).toThrow(expect.objectContaining({ code: 'SELF_INTERSECTION' }));
    expect(() => assertSimplePolygon([pt(0, 0), pt(0, 0), pt(3, 0)])).toThrow(expect.objectContaining({ code: 'DEGENERATE_GEOMETRY' }));
    const narrowNotch = [pt(0, 0), pt(100, 0), pt(100, 100), pt(51, 100), pt(51, 20), pt(49, 20), pt(49, 100), pt(0, 100)];
    expect(() => offsetPolygon(narrowNotch, Array(8).fill(10))).toThrow(expect.objectContaining({ code: 'INVALID_OFFSET' }));
  });

  it('maintains independent physical allowances, including zero and reversed winding', () => {
    const sewing = rect(0, 0, 100, 200);
    const allowances = [10, 5, 20, 0];
    const expected = rect(0, -10, 105, 230);
    expect(offsetPolygon(sewing, allowances)).toEqual(expected);
    const reversed = [...sewing].reverse();
    expect(offsetPolygon(reversed, [20, 5, 10, 0])).toEqual([...expected].reverse());
    expect(offsetPolygon(concave, Array(6).fill(1))).toEqual([pt(-1, -1), pt(11, -1), pt(11, 5), pt(5, 5), pt(5, 11), pt(-1, 11)]);
  });
});

describe('restricted formula graph', () => {
  const width = formula('width', { op: 'multiply', args: [{ ref: 'base' }, { literal: 2 }] });
  const depth = formula('depth', { ref: 'height' });
  const area = formula('area', { op: 'multiply', args: [{ ref: 'width' }, { ref: 'depth' }] });
  it('topologically evaluates and only recalculates descendants of changed values', () => {
    const graph = compileFormulas(['base', 'height'], [area, depth, width]);
    expect(graph.order).toEqual(['width', 'depth', 'area']);
    expect(graph.dependencies.area).toEqual(['width', 'depth']);
    const session = graph.createSession();
    expect(session.evaluate({ height: 4, base: 3 }).values.area).toBe(24);
    expect(session.evaluate({ base: 7, height: 4 }).recalculated).toEqual(['width', 'area']);
    expect(session.evaluate({ base: 7, height: 4 }).recalculated).toEqual([]);
    expect(session.evaluate({ base: 7, height: 4 }).values.area).toBe(56);
  });

  it('rejects cycles, unknown names, unsafe calls, oversized AST and invalid runtime results', () => {
    expect(() => compileFormulas(['base'], [formula('a', { ref: 'b' }), formula('b', { ref: 'a' })])).toThrow(expect.objectContaining({ code: 'CYCLIC_DEPENDENCY' }));
    expect(() => compileFormulas(['base'], [area])).toThrow(expect.objectContaining({ code: 'UNKNOWN_VARIABLE' }));
    expect(() => compileFormulas(['base'], [formula('a', { op: 'constructor', args: [] } as unknown as Expression)])).toThrow(CadError);
    let nested: Expression = { literal: 1 };
    for (let i = 0; i < 26; i++) nested = { op: 'abs', args: [nested] };
    expect(() => compileFormulas([], [formula('a', nested)])).toThrow(expect.objectContaining({ code: 'RESOURCE_LIMIT' }));
    const expression: Expression = { when: { ref: 'flag' }, then: { op: 'divide', args: [{ literal: 1 }, { literal: 0 }] }, otherwise: { literal: 3 } };
    const session = compileFormulas(['flag'], [formula('a', expression)]).createSession();
    expect(session.evaluate({ flag: 0 }).values.a).toBe(3);
    expect(() => session.evaluate({ flag: 1 })).toThrow(CadError);
    expect(() => session.evaluate({})).toThrow(CadError);
    expect(session.evaluate({ flag: 0 }).recalculated).toEqual([]);
  });
});
