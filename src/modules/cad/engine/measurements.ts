import { CadError } from './errors.js';

export type MeasurementUnit = 'mm' | 'cm' | 'in';

export interface MeasurementInput {
  readonly value: string;
  readonly unit: MeasurementUnit;
}

export interface NormalizedMeasurement extends MeasurementInput {
  /** Exact base-10 representation compatible with Studio's numeric snapshot. */
  readonly microns: string;
  readonly mm: number;
}

const MICRONS_PER_UNIT = { mm: 1_000, cm: 10_000, in: 25_400 } as const;
const MICRON_SCALE = 10_000;

export function normalizeMeasurement(input: MeasurementInput): NormalizedMeasurement {
  const { value, unit } = input;
  if (!Object.hasOwn(MICRONS_PER_UNIT, unit) || typeof value !== 'string' || value.length > 12) {
    throw new CadError('INVALID_MEASUREMENT', 'Enter a decimal in mm, cm or in, or a fractional inch.');
  }

  const decimal = /^([0-9]{1,4})(?:\.([0-9]{1,4}))?$/.exec(value);
  if (decimal && decimal[0] !== value) {
    throw new CadError('INVALID_MEASUREMENT', 'Enter the measurement without trailing characters.');
  }

  const factor = MICRONS_PER_UNIT[unit] * MICRON_SCALE;
  let fixedMicrons: number;
  if (decimal) {
    const denominator = 10 ** (decimal[2]?.length ?? 0);
    fixedMicrons = Number(decimal[1]) * factor + Number(decimal[2] ?? 0) * (factor / denominator);
  } else {
    const fraction = unit === 'in' && /^(?:([0-9]{1,3}) )?([0-9]{1,2})\/([0-9]{1,2})$/.exec(value);
    const denominator = fraction ? Number(fraction[3]) : 0;
    const numerator = fraction ? Number(fraction[2]) : 0;
    if (!fraction || fraction[0] !== value || ![2, 4, 8, 16, 32, 64].includes(denominator) ||
      numerator >= denominator) {
      throw new CadError('INVALID_MEASUREMENT', 'Fractional inches require a proper fraction with a denominator from 2 to 64 in powers of two.');
    }
    fixedMicrons = Number(fraction[1] ?? 0) * factor + numerator * (factor / denominator);
  }
  if (fixedMicrons <= 0) {
    throw new CadError('INVALID_MEASUREMENT', 'Measurements must be positive.');
  }

  const whole = Math.floor(fixedMicrons / MICRON_SCALE);
  const fraction = String(fixedMicrons % MICRON_SCALE).padStart(4, '0').replace(/0+$/, '');
  return {
    value, unit,
    microns: fraction ? `${whole}.${fraction}` : String(whole),
    mm: fixedMicrons / (MICRON_SCALE * 1_000),
  };
}

export function verifyStudioMeasurement(input: MeasurementInput & { readonly microns: string }): NormalizedMeasurement {
  const normalized = normalizeMeasurement(input);
  if (input.microns !== normalized.microns) {
    throw new CadError('INVALID_MEASUREMENT', 'The original measurement and the captured Studio conversion disagree.');
  }
  return normalized;
}
