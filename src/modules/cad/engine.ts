import { z } from 'zod';

export type MeasurementUnit = 'cm' | 'in';

export function toCm(value: number, unit: MeasurementUnit): number {
  return unit === 'in' ? Math.round(value * 2.54 * 100) / 100 : Math.round(value * 100) / 100;
}

export function cmToUnit(valueCm: number, unit: MeasurementUnit): number {
  return unit === 'in' ? Math.round((valueCm / 2.54) * 100) / 100 : Math.round(valueCm * 100) / 100;
}

export interface PatternPoint {
  x: number;
  y: number;
}

export interface PatternPieceGeometry {
  pieceCode: string;
  pieceName: string;
  cutQuantity: number;
  onFold: boolean;
  grainAngleDeg: 0 | 90;
  seamAllowanceMm: number;
  widthCm: number;
  heightCm: number;
  svgPathCm: string;
  seamSvgPathCm: string;
  grainline: { start: PatternPoint; end: PatternPoint };
  notches: Array<{ point: PatternPoint; label: string }>;
  darts: Array<{ tip: PatternPoint; leftLeg: PatternPoint; rightLeg: PatternPoint }>;
}

export interface FabricEstimate {
  fabricWidthCm: number;
  estimatedLengthCm: number;
  estimatedMeters: number;
  efficiencyPercent: number;
  isEstimateOnly: boolean;
  constraintsApplied: string[];
}

export interface PatternCalculationOutput {
  templateCode: string;
  formulaSpecVersion: string;
  verificationStatus: 'experimental' | 'experimental' | 'deprecated';
  experimentalWarning: string | null;
  computedMetricsCm: Record<string, number>;
  pieces: PatternPieceGeometry[];
  fabricEstimate: FabricEstimate;
}

export const PrincessBlouseInputSchema = z.object({
  bust_cm: z.number().min(70).max(140),
  waist_cm: z.number().min(56).max(130),
  shoulder_cm: z.number().min(30).max(50),
  length_cm: z.number().min(28).max(52),
  armhole_cm: z.number().min(32).max(60),
  sleeve_length_cm: z.number().min(8).max(62),
  apex_cm: z.number().min(19).max(36),
  seam_allowance_mm: z.number().int().min(0).max(30).default(12),
  fabric_width_cm: z.number().min(75).max(160).default(112),
  allow_grain_rotation: z.boolean().default(false),
});

export type PrincessBlouseInput = z.infer<typeof PrincessBlouseInputSchema>;

export const StraightKurtiInputSchema = z.object({
  bust_cm: z.number().min(72).max(145),
  waist_cm: z.number().min(58).max(135),
  hip_cm: z.number().min(76).max(155),
  shoulder_cm: z.number().min(30).max(50),
  length_cm: z.number().min(70).max(135),
  armhole_cm: z.number().min(34).max(62),
  sleeve_length_cm: z.number().min(10).max(65),
  seam_allowance_mm: z.number().int().min(0).max(30).default(15),
  fabric_width_cm: z.number().min(75).max(160).default(112),
  allow_grain_rotation: z.boolean().default(false),
});

function round2(n: number): number {
  return Math.round(n * 100) / 100;
}

function estimateFabricRequirement(
  pieces: PatternPieceGeometry[],
  fabricWidthCm: number,
  allowGrainRotation: boolean
): FabricEstimate {
  const spacingCm = 1.5;
  const usableWidth = Math.max(40, fabricWidthCm - 3); // 1.5cm selvedge allowance each side
  let cursorX = 0;
  let cursorY = 0;
  let rowHeight = 0;
  let totalPieceArea = 0;

  // Expand pieces by cutQuantity; unfold symmetrical onFold panels to calculate true full single-layer fabric requirement
  const expanded: Array<{ w: number; h: number }> = [];
  for (const p of pieces) {
    const unfoldedWidth = p.onFold ? p.widthCm * 2 : p.widthCm;
    for (let i = 0; i < p.cutQuantity; i++) {
      let w = unfoldedWidth + spacingCm;
      let h = p.heightCm + spacingCm;
      // Rotate 90deg only if grain rotation is explicitly allowed
      if (allowGrainRotation && w > usableWidth && h <= usableWidth) {
        const tmp = w;
        w = h;
        h = tmp;
      }
      expanded.push({ w, h });
      totalPieceArea += unfoldedWidth * p.heightCm;
    }
  }

  for (const box of expanded) {
    if (cursorX + box.w > usableWidth) {
      cursorX = 0;
      cursorY += rowHeight;
      rowHeight = 0;
    }
    cursorX += box.w;
    rowHeight = Math.max(rowHeight, box.h);
  }

  const estimatedLengthCm = round2(cursorY + rowHeight + 4);
  const totalFabricArea = Math.max(1, fabricWidthCm * estimatedLengthCm);
  const efficiencyPercent = Math.min(95, round2((totalPieceArea / totalFabricArea) * 100));

  return {
    fabricWidthCm,
    estimatedLengthCm,
    estimatedMeters: round2(estimatedLengthCm / 100),
    efficiencyPercent,
    isEstimateOnly: true,
    constraintsApplied: [
      `Selvedge margin: 1.5cm per edge`,
      `Inter-piece cutting gap: ${spacingCm}cm`,
      allowGrainRotation ? 'Cross-grain rotation permitted' : 'Strict lengthwise grainline locked',
    ],
  };
}

export function calculatePrincessBlousePattern(input: PrincessBlouseInput): PatternCalculationOutput {
  const easeQuarterBustCm = 1.25; // 5.0cm full bust ease
  const quarterBustWithEase = round2(input.bust_cm / 4 + easeQuarterBustCm);
  const quarterWaist = round2(input.waist_cm / 4);
  const halfShoulder = round2(input.shoulder_cm / 2);
  const armholeDepth = round2(input.armhole_cm * 0.4);
  const saCm = round2(input.seam_allowance_mm / 10);

  const frontCenterWidth = round2(quarterBustWithEase * 0.48);
  const frontSideWidth = round2(quarterBustWithEase * 0.56);
  const princessCurveDrop = round2(Math.min(input.apex_cm, input.length_cm - 6));

  const frontCenterPath = [
    `M 0 0`,
    `L ${round2(halfShoulder * 0.52)} 0`,
    `L ${round2(halfShoulder * 0.65)} ${round2(armholeDepth * 0.42)}`,
    `Q ${frontCenterWidth} ${princessCurveDrop} ${round2(quarterWaist * 0.52)} ${input.length_cm}`,
    `L 0 ${input.length_cm}`,
    `Z`,
  ].join(' ');

  const frontCenterSeamPath = `M 0 ${-saCm} L ${round2(frontCenterWidth + saCm)} ${-saCm} L ${round2(frontCenterWidth + saCm)} ${round2(input.length_cm + saCm)} L 0 ${round2(input.length_cm + saCm)} Z`;

  const frontSidePath = [
    `M 0 ${round2(armholeDepth * 0.35)}`,
    `Q ${round2(frontSideWidth * 0.45)} ${round2(armholeDepth * 0.88)} ${frontSideWidth} ${armholeDepth}`,
    `L ${round2(quarterWaist * 0.55)} ${input.length_cm}`,
    `L 0 ${input.length_cm}`,
    `Q ${round2(frontSideWidth * 0.16)} ${princessCurveDrop} 0 ${round2(armholeDepth * 0.35)}`,
    `Z`,
  ].join(' ');

  const frontSideSeamPath = `M ${-saCm} ${round2(armholeDepth * 0.35 - saCm)} L ${round2(frontSideWidth + saCm)} ${round2(armholeDepth - saCm)} L ${round2(quarterWaist * 0.55 + saCm)} ${round2(input.length_cm + saCm)} L ${-saCm} ${round2(input.length_cm + saCm)} Z`;

  const backNeckWidth = round2(halfShoulder * 0.42);
  const backPanelPath = [
    `M 0 8.5`,
    `Q ${round2(backNeckWidth * 0.85)} 8.5 ${backNeckWidth} 0`,
    `L ${halfShoulder} 1.5`,
    `Q ${round2(halfShoulder * 0.94)} ${round2(armholeDepth * 0.72)} ${quarterBustWithEase} ${armholeDepth}`,
    `L ${round2(quarterWaist + 2.5)} ${input.length_cm}`,
    `L 0 ${input.length_cm}`,
    `Z`,
  ].join(' ');

  const backPanelSeamPath = `M 0 ${-saCm} L ${round2(quarterBustWithEase + saCm)} ${-saCm} L ${round2(quarterBustWithEase + saCm)} ${round2(input.length_cm + saCm)} L 0 ${round2(input.length_cm + saCm)} Z`;

  const sleeveCapHeight = round2(input.armhole_cm * 0.28);
  const sleeveHalfWidth = round2(input.armhole_cm * 0.44);
  const sleeveCuffHalf = round2(sleeveHalfWidth * 0.78);
  const sleevePath = [
    `M 0 ${sleeveCapHeight}`,
    `Q ${round2(sleeveHalfWidth * 0.5)} 0 ${sleeveHalfWidth} 0`,
    `Q ${round2(sleeveHalfWidth * 1.5)} 0 ${round2(sleeveHalfWidth * 2)} ${sleeveCapHeight}`,
    `L ${round2(sleeveHalfWidth + sleeveCuffHalf)} ${input.sleeve_length_cm}`,
    `L ${round2(sleeveHalfWidth - sleeveCuffHalf)} ${input.sleeve_length_cm}`,
    `Z`,
  ].join(' ');

  const sleeveSeamPath = `M ${-saCm} ${-saCm} L ${round2(sleeveHalfWidth * 2 + saCm)} ${-saCm} L ${round2(sleeveHalfWidth * 2 + saCm)} ${round2(input.sleeve_length_cm + saCm)} L ${-saCm} ${round2(input.sleeve_length_cm + saCm)} Z`;

  const pieces: PatternPieceGeometry[] = [
    {
      pieceCode: 'front_center',
      pieceName: 'Front Center Panel',
      cutQuantity: 1,
      onFold: true,
      grainAngleDeg: 0,
      seamAllowanceMm: input.seam_allowance_mm,
      widthCm: frontCenterWidth,
      heightCm: input.length_cm,
      svgPathCm: frontCenterPath,
      seamSvgPathCm: frontCenterSeamPath,
      grainline: { start: { x: 4, y: 8 }, end: { x: 4, y: round2(input.length_cm - 6) } },
      notches: [{ point: { x: frontCenterWidth, y: princessCurveDrop }, label: 'Apex Match' }],
      darts: [],
    },
    {
      pieceCode: 'front_side_princess',
      pieceName: 'Front Princess Side',
      cutQuantity: 2,
      onFold: false,
      grainAngleDeg: 0,
      seamAllowanceMm: input.seam_allowance_mm,
      widthCm: frontSideWidth,
      heightCm: input.length_cm,
      svgPathCm: frontSidePath,
      seamSvgPathCm: frontSideSeamPath,
      grainline: { start: { x: round2(frontSideWidth * 0.5), y: round2(armholeDepth + 2) }, end: { x: round2(frontSideWidth * 0.5), y: round2(input.length_cm - 4) } },
      notches: [{ point: { x: 0, y: princessCurveDrop }, label: 'Princess Apex' }],
      darts: [],
    },
    {
      pieceCode: 'back_panel',
      pieceName: 'Back Bodice Panel',
      cutQuantity: 1,
      onFold: true,
      grainAngleDeg: 0,
      seamAllowanceMm: input.seam_allowance_mm,
      widthCm: quarterBustWithEase,
      heightCm: input.length_cm,
      svgPathCm: backPanelPath,
      seamSvgPathCm: backPanelSeamPath,
      grainline: { start: { x: 5, y: 12 }, end: { x: 5, y: round2(input.length_cm - 5) } },
      notches: [{ point: { x: quarterBustWithEase, y: armholeDepth }, label: 'Underarm' }],
      darts: [
        {
          tip: { x: round2(quarterWaist * 0.52), y: round2(input.length_cm - 11) },
          leftLeg: { x: round2(quarterWaist * 0.52 - 1.25), y: input.length_cm },
          rightLeg: { x: round2(quarterWaist * 0.52 + 1.25), y: input.length_cm },
        },
      ],
    },
    {
      pieceCode: 'sleeve',
      pieceName: 'Calibrated Sleeve',
      cutQuantity: 2,
      onFold: false,
      grainAngleDeg: 0,
      seamAllowanceMm: input.seam_allowance_mm,
      widthCm: round2(sleeveHalfWidth * 2),
      heightCm: input.sleeve_length_cm,
      svgPathCm: sleevePath,
      seamSvgPathCm: sleeveSeamPath,
      grainline: { start: { x: sleeveHalfWidth, y: 4 }, end: { x: sleeveHalfWidth, y: round2(input.sleeve_length_cm - 3) } },
      notches: [{ point: { x: sleeveHalfWidth, y: 0 }, label: 'Shoulder Crown' }],
      darts: [],
    },
  ];

  return {
    templateCode: 'princess_blouse_v1',
    formulaSpecVersion: 'tp-blouse-1.0.0',
    verificationStatus: 'experimental',
    experimentalWarning: 'Legacy prototype. Drafting and physical fit require independent review. Do not use for cutting.',
    computedMetricsCm: {
      quarter_bust_with_ease_cm: quarterBustWithEase,
      quarter_waist_cm: quarterWaist,
      armhole_depth_cm: armholeDepth,
      half_shoulder_cm: halfShoulder,
      sleeve_cap_height_cm: sleeveCapHeight,
    },
    pieces,
    fabricEstimate: estimateFabricRequirement(pieces, input.fabric_width_cm, input.allow_grain_rotation),
  };
}

export function calculateStraightKurtiPattern(input: z.infer<typeof StraightKurtiInputSchema>): PatternCalculationOutput {
  const quarterBust = round2(input.bust_cm / 4 + 2.0);
  const quarterWaist = round2(input.waist_cm / 4 + 1.5);
  const quarterHip = round2(input.hip_cm / 4 + 2.0);
  const halfShoulder = round2(input.shoulder_cm / 2);
  const armholeDepth = round2(input.armhole_cm * 0.42);
  const waistY = round2(input.length_cm * 0.38);
  const hipY = round2(input.length_cm * 0.56);
  const saCm = round2(input.seam_allowance_mm / 10);

  const frontPath = [
    `M 0 11`,
    `Q ${round2(halfShoulder * 0.42)} 11 ${round2(halfShoulder * 0.45)} 0`,
    `L ${halfShoulder} 1.5`,
    `Q ${round2(halfShoulder * 0.92)} ${round2(armholeDepth * 0.78)} ${quarterBust} ${armholeDepth}`,
    `L ${quarterWaist} ${waistY}`,
    `L ${quarterHip} ${hipY}`,
    `L ${round2(quarterHip + 1.5)} ${input.length_cm}`,
    `L 0 ${input.length_cm}`,
    `Z`,
  ].join(' ');

  const frontSeamPath = `M 0 ${-saCm} L ${round2(quarterHip + 1.5 + saCm)} ${-saCm} L ${round2(quarterHip + 1.5 + saCm)} ${round2(input.length_cm + saCm)} L 0 ${round2(input.length_cm + saCm)} Z`;

  const pieces: PatternPieceGeometry[] = [
    {
      pieceCode: 'front_bodice',
      pieceName: 'Front Kurti Panel',
      cutQuantity: 1,
      onFold: true,
      grainAngleDeg: 0,
      seamAllowanceMm: input.seam_allowance_mm,
      widthCm: round2(quarterHip + 1.5),
      heightCm: input.length_cm,
      svgPathCm: frontPath,
      seamSvgPathCm: frontSeamPath,
      grainline: { start: { x: 6, y: 14 }, end: { x: 6, y: round2(input.length_cm - 8) } },
      notches: [
        { point: { x: quarterWaist, y: waistY }, label: 'Waist' },
        { point: { x: quarterHip, y: hipY }, label: 'Slit Start' },
      ],
      darts: [],
    },
    {
      pieceCode: 'back_bodice',
      pieceName: 'Back Kurti Panel',
      cutQuantity: 1,
      onFold: true,
      grainAngleDeg: 0,
      seamAllowanceMm: input.seam_allowance_mm,
      widthCm: round2(quarterHip + 1.5),
      heightCm: input.length_cm,
      svgPathCm: frontPath,
      seamSvgPathCm: frontSeamPath,
      grainline: { start: { x: 6, y: 14 }, end: { x: 6, y: round2(input.length_cm - 8) } },
      notches: [{ point: { x: quarterHip, y: hipY }, label: 'Slit Start' }],
      darts: [],
    },
  ];

  return {
    templateCode: 'straight_kurti_v1',
    formulaSpecVersion: 'tp-kurti-1.0.0',
    verificationStatus: 'experimental',
    experimentalWarning: 'Legacy prototype. Drafting and physical fit require independent review. Do not use for cutting.',
    computedMetricsCm: {
      quarter_bust_with_ease_cm: quarterBust,
      quarter_waist_with_ease_cm: quarterWaist,
      quarter_hip_with_ease_cm: quarterHip,
      armhole_depth_cm: armholeDepth,
    },
    pieces,
    fabricEstimate: estimateFabricRequirement(pieces, input.fabric_width_cm, input.allow_grain_rotation),
  };
}
