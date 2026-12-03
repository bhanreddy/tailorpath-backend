import { evaluateCurve } from './curves.js';
import type { Curve, Point2D } from './geometry.js';

export function curvePath(curves: readonly Curve[], offsetX = 0) {
  if (!curves.length) return '';
  const p = ({ x, y }: Point2D) => `${x + offsetX} ${y}`;
  return 'M ' + p(evaluateCurve(curves[0]!, 0)) + curves.map((curve) => {
    if (curve.kind === 'line') return ' L ' + p(curve.end);
    if (curve.kind === 'quadratic') return ' Q ' + p(curve.control) + ' ' + p(curve.end);
    if (curve.kind === 'cubic') return ' C ' + p(curve.control1) + ' ' + p(curve.control2) + ' ' + p(curve.end);
    if (Math.abs(curve.sweep) === 2 * Math.PI) {
      const segment = ` A ${curve.radius} ${curve.radius} 0 0 ${curve.sweep > 0 ? 1 : 0} `;
      return segment + p(evaluateCurve(curve, 0.5)) + segment + p(evaluateCurve(curve, 1));
    }
    const flags = `0 ${Math.abs(curve.sweep) > Math.PI ? 1 : 0} ${curve.sweep > 0 ? 1 : 0}`;
    return ` A ${curve.radius} ${curve.radius} ${flags} ${p(evaluateCurve(curve, 1))}`;
  }).join('');
}
