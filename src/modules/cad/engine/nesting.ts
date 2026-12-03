import { CadError } from './errors.js';
import { bounds, distance, EPSILON_MM, type Bounds, type Point2D, type Polygon } from './geometry.js';
import { assertSimplePolygon, polygonDistance, signedArea } from './polygons.js';
import type { PatternDocument, PatternEdge } from './pattern.js';

export interface FabricSpecification {
  readonly material: string;
  readonly widthMm: number;
  readonly lengthMm?: number;
  readonly selvageMm: number;
  readonly spacingMm: number;
  readonly endMarginMm: number;
  readonly directional: boolean;
  readonly fold: 'open' | 'left' | 'right';
  readonly crossGrain?: boolean;
  readonly defects?: readonly Bounds[];
}

type Angle = 0 | 90 | 180 | 270;
export interface MarkerPlacement {
  readonly instanceId: string;
  readonly x: number;
  readonly y: number;
  readonly angle: Angle;
  readonly mirrored: boolean;
  readonly locked?: boolean;
}

export interface MarkerIssue { readonly code: string; readonly instanceId?: string; readonly otherId?: string }
export interface MarkerLayout {
  readonly placements: readonly MarkerPlacement[];
  readonly contours: readonly { readonly instanceId: string; readonly points: Polygon }[];
  readonly issues: readonly MarkerIssue[];
  readonly unplaced: readonly string[];
  readonly valid: boolean;
  readonly requiredLengthMm: number;
  readonly usableWidthMm: number;
  readonly pieceAreaMm2: number;
  readonly markerAreaMm2: number;
  readonly unusedAreaMm2: number;
  readonly utilization: number;
  readonly attempted: number;
}

interface Instance {
  readonly id: string;
  readonly polygon: Polygon;
  readonly angles: readonly Angle[];
  readonly mirrored: boolean;
  readonly fold?: PatternEdge;
  readonly grain: Point2D;
}

interface Shape {
  readonly points: Polygon;
  readonly box: Bounds;
  readonly fold?: readonly [Point2D, Point2D];
}

const MAX_INSTANCES = 40;
const MAX_ATTEMPTS = 6_000;
const GRAIN_TOLERANCE = 1e-5;

function checkFabric(fabric: FabricSpecification) {
  if (!(fabric.widthMm >= 50 && fabric.widthMm <= 5_000) ||
    !(fabric.selvageMm >= 0 && fabric.selvageMm < fabric.widthMm / 2) ||
    !(fabric.spacingMm >= 0.5 && fabric.spacingMm <= 50) ||
    !(fabric.endMarginMm >= 0 && fabric.endMarginMm <= 100) ||
    (fabric.lengthMm !== undefined && !(fabric.lengthMm > 2 * fabric.endMarginMm && fabric.lengthMm <= 100_000)) ||
    !['open','left','right'].includes(fabric.fold) || (fabric.defects?.length ?? 0) > 12) {
    throw new CadError('INVALID_INPUT', 'Fabric dimensions, spacing, fold or margins are invalid.');
  }
  for (const box of fabric.defects ?? []) {
    if (!(box.minX >= 0 && box.minX < box.maxX && box.maxX <= fabric.widthMm &&
      box.minY >= 0 && box.minY < box.maxY && box.maxY <= (fabric.lengthMm ?? 100_000))) {
      throw new CadError('INVALID_INPUT', 'Defect boundaries must lie inside the fabric.');
    }
  }
}

function expand(document: PatternDocument, fabric: FabricSpecification): Instance[] {
  checkFabric(fabric);
  if (!document.geometryValid) throw new CadError('INVALID_GEOMETRY', 'Resolve blocking pattern issues before planning fabric.');
  const instances: Instance[] = [];
  for (const piece of document.pieces) {
    if (piece.material !== fabric.material) continue;
    if (!piece.cutLine) throw new CadError('INVALID_GEOMETRY', 'A valid cut contour is required.', piece.id);
    assertSimplePolygon(piece.cutLine);
    const fold = piece.edges.find((edge) => edge.role === 'fold');
    const { start, end } = piece.grainline;
    const grain = { x: end.x - start.x, y: end.y - start.y };
    const angles: Angle[] = piece.rotation === 'fixed' ? [0] : piece.rotation === 'reverse' ? [0, 180] : [0, 90, 180, 270];
    for (let i = 0; i < piece.cutQuantity; i++) {
      instances.push({ id: piece.id + ':' + (i + 1), polygon: piece.cutLine, mirrored: piece.mirrorPair && i % 2 === 1, angles, fold, grain });
      if (instances.length > MAX_INSTANCES) throw new CadError('RESOURCE_LIMIT', 'Cut instance limit exceeded.');
    }
  }
  if (!instances.length) throw new CadError('INVALID_INPUT', 'This revision has no pieces assigned to the selected material.');
  return instances;
}

function turn({ x, y }: Point2D, angle: Angle, mirrored: boolean): Point2D {
  const across = mirrored ? -x : x;
  switch (angle) {
    case 90: return { x: -y, y: across };
    case 180: return { x: -across, y: -y };
    case 270: return { x: y, y: -across };
    default: return { x: across, y };
  }
}

function allowed(instance: Instance, fabric: FabricSpecification, angle: Angle, mirrored: boolean) {
  if (!instance.angles.includes(angle) || mirrored !== instance.mirrored) return false;
  const grain = turn(instance.grain, angle, mirrored);
  const tolerance = Math.hypot(grain.x, grain.y) * GRAIN_TOLERANCE;
  if (fabric.directional) return Math.abs(grain.x) <= tolerance && grain.y > 0;
  return Math.abs(grain.x) <= tolerance || (fabric.crossGrain === true && Math.abs(grain.y) <= tolerance);
}

function orient(instance: Instance, angle: Angle, mirrored: boolean): Shape {
  const turned = instance.polygon.map((point) => turn(point, angle, mirrored));
  const box = bounds(turned);
  const shift = (point: Point2D) => ({ x: point.x - box.minX, y: point.y - box.minY });
  const fold = instance.fold?.curve;
  return { points: turned.map(shift), box: { minX: 0, minY: 0, maxX: box.maxX - box.minX, maxY: box.maxY - box.minY },
    fold: fold?.kind === 'line' ? [shift(turn(fold.start, angle, mirrored)), shift(turn(fold.end, angle, mirrored))] : undefined };
}

function place(shape: Shape, x: number, y: number): Shape {
  const shift = (point: Point2D) => ({ x: point.x + x, y: point.y + y });
  return { points: shape.points.map(shift), box: { minX: x, minY: y, maxX: x + shape.box.maxX, maxY: y + shape.box.maxY },
    fold: shape.fold && [shift(shape.fold[0]), shift(shape.fold[1])] };
}

function fabricEdges(fabric: FabricSpecification) {
  return [fabric.fold === 'left' ? 0 : fabric.selvageMm, fabric.widthMm - (fabric.fold === 'right' ? 0 : fabric.selvageMm)] as const;
}

function rectangle(box: Bounds): Polygon {
  return [{x:box.minX,y:box.minY},{x:box.maxX,y:box.minY},{x:box.maxX,y:box.maxY},{x:box.minX,y:box.maxY}];
}

function near(a: Bounds, b: Bounds, gap: number) {
  return a.maxX + gap > b.minX && b.maxX + gap > a.minX &&
    a.maxY + gap > b.minY && b.maxY + gap > a.minY;
}

function conflicts(a: Shape, b: Shape, gap: number) {
  return near(a.box, b.box, gap) && polygonDistance(a.points, b.points) < gap - EPSILON_MM;
}

function checkPlacement(shape: Shape, instance: Instance, fabric: FabricSpecification, defects: readonly Shape[]): string | null {
  const [left, right] = fabricEdges(fabric);
  if (shape.box.minX < left - EPSILON_MM || shape.box.maxX > right + EPSILON_MM ||
    shape.box.minY < fabric.endMarginMm - EPSILON_MM ||
    shape.box.maxY + fabric.endMarginMm > (fabric.lengthMm ?? 100_000) + EPSILON_MM) return 'FABRIC_BOUNDARY';
  if (instance.fold) {
    const x = fabric.fold === 'left' ? left : right;
    if (!shape.fold || fabric.fold === 'open' || shape.fold.some((point) => Math.abs(point.x - x) > 0.001) ||
      distance(shape.fold[0], shape.fold[1]) < 1) return 'FOLD_ALIGNMENT';
  }
  return defects.some((defect) => conflicts(shape, defect, fabric.spacingMm)) ? 'DEFECT_CLEARANCE' : null;
}

function defectsFor(fabric: FabricSpecification): Shape[] {
  return (fabric.defects ?? []).map((box) => ({ box, points: rectangle(box) }));
}

export function validateMarker(document: PatternDocument, fabric: FabricSpecification, placements: readonly MarkerPlacement[]): MarkerLayout {
  if (placements.length > MAX_INSTANCES) throw new CadError('RESOURCE_LIMIT', 'Placement limit exceeded.');
  const instances = expand(document, fabric);
  const byId = new Map(instances.map((instance) => [instance.id, instance]));
  const accepted: { instanceId: string; shape: Shape }[] = [];
  const issues: MarkerIssue[] = [];
  const seen = new Set<string>();
  const defects = defectsFor(fabric);
  for (const entry of placements) {
    const instance = byId.get(entry.instanceId);
    if (!instance || seen.has(entry.instanceId)) {
      issues.push({ code: 'UNKNOWN_OR_DUPLICATE_INSTANCE', instanceId: entry.instanceId });
      continue;
    }
    seen.add(entry.instanceId);
    if (!Number.isFinite(entry.x) || !Number.isFinite(entry.y) || !allowed(instance, fabric, entry.angle, entry.mirrored)) {
      issues.push({ code: 'GRAIN_OR_MIRROR', instanceId: entry.instanceId });
      continue;
    }
    const shape = place(orient(instance, entry.angle, entry.mirrored), entry.x, entry.y);
    const error = checkPlacement(shape, instance, fabric, defects);
    if (error) issues.push({ code: error, instanceId: entry.instanceId });
    for (const prior of accepted) {
      if (conflicts(shape, prior.shape, fabric.spacingMm)) {
        issues.push({ code: 'OVERLAP_OR_SPACING', instanceId: entry.instanceId, otherId: prior.instanceId });
      }
    }
    accepted.push({ instanceId: entry.instanceId, shape });
  }
  const unplaced = instances.filter(({ id }) => !seen.has(id)).map(({ id }) => id);
  for (const instanceId of unplaced) issues.push({ code: 'UNPLACED', instanceId });
  const requiredLengthMm = accepted.length ? Math.max(...accepted.map(({ shape }) => shape.box.maxY)) + fabric.endMarginMm : 0;
  const [left, right] = fabricEdges(fabric);
  const usableWidthMm = right - left;
  const pieceAreaMm2 = accepted.reduce((sum, { shape }) => sum + Math.abs(signedArea(shape.points)), 0);
  const markerAreaMm2 = usableWidthMm * requiredLengthMm;
  const valid = issues.length === 0;
  return { placements, contours: accepted.map(({ instanceId, shape }) => ({ instanceId, points: shape.points })),
    issues, unplaced, requiredLengthMm, usableWidthMm, pieceAreaMm2, markerAreaMm2,
    unusedAreaMm2: valid ? markerAreaMm2 - pieceAreaMm2 : 0,
    utilization: valid && markerAreaMm2 > 0 ? pieceAreaMm2 / markerAreaMm2 : 0, valid, attempted: 0 };
}

function orderedUnique(values: number[]) {
  return [...new Set(values)].sort((a,b) => a-b);
}

export function planMarker(document: PatternDocument, fabric: FabricSpecification, options: {
  readonly seed?: number; readonly improve?: boolean; readonly locked?: readonly MarkerPlacement[];
  readonly cancelled?: () => boolean; readonly progress?: (complete: number, total: number) => void;
} = {}): MarkerLayout {
  const instances = expand(document, fabric);
  const locked = options.locked ?? [];
  if (validateMarker(document, fabric, locked).issues.some(({code}) => code !== 'UNPLACED')) {
    throw new CadError('INVALID_INPUT', 'Locked placements must satisfy fabric and spacing constraints.');
  }
  let seed = options.seed ?? 0;
  const order = new Map(instances.map(({ id }) => [id, (seed = (Math.imul(seed, 1_664_525) + 1_013_904_223) >>> 0)]));
  const priorities = [(a: Instance, b: Instance) => Math.abs(signedArea(b.polygon)) - Math.abs(signedArea(a.polygon))];
  if (options.improve) {
    priorities.push((a, b) => bounds(b.polygon).maxY - bounds(b.polygon).minY -
      (bounds(a.polygon).maxY - bounds(a.polygon).minY), (a,b) => order.get(a.id)! - order.get(b.id)!);
  }
  const [left,right] = fabricEdges(fabric);
  const defects = defectsFor(fabric);
  let attempted = 0;
  let best: MarkerLayout | undefined;
  const perPass = Math.floor(MAX_ATTEMPTS / priorities.length);
  for (const [pass, priority] of priorities.entries()) {
    const placed = locked.map((entry) => ({ entry, shape: place(orient(instances.find(({ id }) => id === entry.instanceId)!,
      entry.angle, entry.mirrored), entry.x, entry.y) }));
    const pending = instances.filter(({ id }) => !locked.some(({ instanceId }) => id === instanceId));
    pending.sort((a,b) => priority(a,b) || (a.id < b.id ? -1 : 1));
    let passAttempts = 0;
    for (const [index,instance] of pending.entries()) {
      if (options.cancelled?.()) throw new CadError('INVALID_INPUT', 'Marker planning was cancelled.');
      let candidate: (typeof placed)[number] | undefined;
      const boundaries = [...defects, ...placed.map(({shape}) => shape)];
      for (const angle of instance.angles) {
        if (!allowed(instance, fabric, angle, instance.mirrored)) continue;
        const shape = orient(instance, angle, instance.mirrored);
        const xs = instance.fold ? fabric.fold === 'open' ? [] : [fabric.fold === 'left' ? left : right - shape.box.maxX]
          : orderedUnique([left, right - shape.box.maxX, ...boundaries.flatMap(({box}) =>
            [box.minX, box.maxX + fabric.spacingMm, box.minX - shape.box.maxX - fabric.spacingMm, (box.minX + box.maxX - shape.box.maxX) / 2])]);
        const ys = orderedUnique([fabric.endMarginMm, ...boundaries.flatMap(({box}) => [box.minY, box.maxY + fabric.spacingMm, (box.minY + box.maxY - shape.box.maxY) / 2])]);
        for (const y of ys) {
          if (candidate && y + shape.box.maxY > candidate.shape.box.maxY + EPSILON_MM) break;
          for (const x of xs) {
            if (passAttempts >= perPass) break;
            attempted++;
            passAttempts++;
            if ((attempted & 63) === 0 && options.cancelled?.()) throw new CadError('INVALID_INPUT', 'Marker planning was cancelled.');
            const variant = place(shape, x, y);
            if (candidate && variant.box.maxY === candidate.shape.box.maxY && x >= candidate.entry.x) continue;
            if (checkPlacement(variant, instance, fabric, defects) ||
              placed.some(({shape: existing}) => conflicts(variant, existing, fabric.spacingMm))) continue;
            candidate = { entry: { instanceId: instance.id, x, y, angle, mirrored: instance.mirrored }, shape: variant };
          }
        }
      }
      if (candidate) placed.push(candidate);
      options.progress?.(pass * pending.length + index + 1, priorities.length * pending.length);
    }
    const layout = validateMarker(document, fabric, placed.map(({ entry }) => entry));
    if (!best || layout.unplaced.length < best.unplaced.length ||
      (layout.unplaced.length === best.unplaced.length && layout.requiredLengthMm < best.requiredLengthMm)) best = layout;
  }
  return { ...best!, attempted };
}
