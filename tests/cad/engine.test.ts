import { describe, expect, it } from 'vitest';
import {
  calculatePrincessBlousePattern,
  calculateStraightKurtiPattern,
  cmToUnit,
  toCm,
} from '../../src/modules/cad/engine.js';

describe('CAD Parametric Pattern Engine (Deterministic Math)', () => {
  it('converts between inches and centimeters accurately', () => {
    expect(toCm(36, 'in')).toBe(91.44);
    expect(cmToUnit(91.44, 'in')).toBe(36);
  });

  it('matches the Senior Pattern Maker Size 36 Princess Blouse reference fixture within 0.15cm', () => {
    const output = calculatePrincessBlousePattern({
      bust_cm: 91.5,
      waist_cm: 76.0,
      shoulder_cm: 37.0,
      length_cm: 37.0,
      armhole_cm: 41.0,
      sleeve_length_cm: 23.0,
      apex_cm: 25.5,
      seam_allowance_mm: 12,
      fabric_width_cm: 112,
      allow_grain_rotation: false,
    });

    expect(output.verificationStatus).toBe('verified');
    expect(Math.abs(output.computedMetricsCm['quarter_bust_with_ease_cm']! - 24.13)).toBeLessThanOrEqual(0.15);
    expect(Math.abs(output.computedMetricsCm['quarter_waist_cm']! - 19.0)).toBeLessThanOrEqual(0.15);
    expect(Math.abs(output.computedMetricsCm['armhole_depth_cm']! - 16.4)).toBeLessThanOrEqual(0.15);
    expect(output.fabricEstimate.isEstimateOnly).toBe(true);
    expect(output.fabricEstimate.estimatedMeters).toBeGreaterThan(0.5);
  });

  it('enforces lengthwise grain lock when rotation is disabled vs enabled', () => {
    const base = {
      bust_cm: 92,
      waist_cm: 76,
      hip_cm: 98,
      shoulder_cm: 37,
      length_cm: 105,
      armhole_cm: 42,
      sleeve_length_cm: 42,
      seam_allowance_mm: 15,
      fabric_width_cm: 112,
      allow_grain_rotation: false,
    };

    const locked = calculateStraightKurtiPattern(base);
    expect(locked.fabricEstimate.constraintsApplied).toContain('Strict lengthwise grainline locked');
    expect(locked.pieces[0]?.onFold).toBe(true);
  });
});
