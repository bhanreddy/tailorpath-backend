import { CadError } from './errors.js';

type Operator = keyof typeof OPERATORS;
export type Expression =
  | { readonly literal: number }
  | { readonly ref: string }
  | { readonly op: Operator; readonly args: readonly Expression[] }
  | { readonly when: Expression; readonly then: Expression; readonly otherwise: Expression };

export interface FormulaDefinition {
  readonly id: string;
  readonly purpose: string;
  readonly source: string;
  readonly expression: Expression;
}

const OPERATORS = {
  add: { arity: 2, apply: ([a, b]: number[]) => a! + b! },
  subtract: { arity: 2, apply: ([a, b]: number[]) => a! - b! },
  multiply: { arity: 2, apply: ([a, b]: number[]) => a! * b! },
  divide: { arity: 2, apply: ([a, b]: number[]) => a! / b! },
  min: { arity: 2, apply: ([a, b]: number[]) => Math.min(a!, b!) },
  max: { arity: 2, apply: ([a, b]: number[]) => Math.max(a!, b!) },
  abs: { arity: 1, apply: ([a]: number[]) => Math.abs(a!) },
  sqrt: { arity: 1, apply: ([a]: number[]) => Math.sqrt(a!) },
  sin: { arity: 1, apply: ([a]: number[]) => Math.sin(a!) },
  cos: { arity: 1, apply: ([a]: number[]) => Math.cos(a!) },
  atan2: { arity: 2, apply: ([y, x]: number[]) => Math.atan2(y!, x!) },
  less: { arity: 2, apply: ([a, b]: number[]) => Number(a! < b!) },
  equal: { arity: 2, apply: ([a, b]: number[]) => Number(a === b) },
  distance: { arity: 4, apply: ([x, y, u, v]: number[]) => Math.hypot(u! - x!, v! - y!) },
  lerp: { arity: 3, apply: ([a, b, t]: number[]) => a! + (b! - a!) * t! },
} as const;

const MAX_VALUE = 1e12;
const MAX_VARIABLES = 256;
const MAX_EXPRESSION_DEPTH = 24;
const MAX_EXPRESSION_NODES = 2_048;

export function isFormulaIdentifier(value: unknown): value is string {
  return typeof value === 'string' && value.length <= 64 && /^[a-zA-Z][a-zA-Z0-9_]*$/.exec(value)?.[0] === value &&
    !Object.hasOwn(Object.prototype, value);
}

function checkedNumber(value: unknown, id: string, code: 'INVALID_INPUT' | 'INVALID_FORMULA'): number {
  if (typeof value !== 'number' || !Number.isFinite(value) || Math.abs(value) > MAX_VALUE) {
    throw new CadError(code, 'Value must be finite and within the formula numeric range.', id);
  }
  return value === 0 ? 0 : value;
}

type Lookup = (name: string) => number;
type Evaluate = (lookup: Lookup) => number;

function compileExpression(
  raw: unknown, id: string, dependencies: Set<string>, budget: { remaining: number }, depth: number,
): Evaluate {
  if (--budget.remaining < 0 || depth > MAX_EXPRESSION_DEPTH) {
    throw new CadError('RESOURCE_LIMIT', 'Formula expression budget exceeded.', id);
  }
  const invalid = () => new CadError('INVALID_FORMULA', 'Expression does not match the formula grammar.', id);
  if (typeof raw !== 'object' || raw === null || Array.isArray(raw)) throw invalid();
  const node = raw as Record<string, unknown>;
  const keys = Object.keys(node);
  const child = (value: unknown) => compileExpression(value, id, dependencies, budget, depth + 1);
  if (keys.length === 1 && Object.hasOwn(node, 'literal')) {
    const value = checkedNumber(node.literal, id, 'INVALID_FORMULA');
    return () => value;
  }
  if (keys.length === 1 && Object.hasOwn(node, 'ref') && isFormulaIdentifier(node.ref)) {
    const ref = node.ref;
    dependencies.add(ref);
    return (lookup) => lookup(ref);
  }
  if (keys.length === 2 && Object.hasOwn(node, 'op') && Object.hasOwn(node, 'args') &&
    typeof node.op === 'string' && Object.hasOwn(OPERATORS, node.op) && Array.isArray(node.args)) {
    const operator = OPERATORS[node.op as Operator];
    if (node.args.length !== operator.arity) throw invalid();
    const args = Array.from(node.args, child);
    return (lookup) => checkedNumber(operator.apply(args.map((arg) => arg(lookup))), id, 'INVALID_FORMULA');
  }
  if (keys.length === 3 && ['when', 'then', 'otherwise'].every((key) => Object.hasOwn(node, key))) {
    const when = child(node.when), then = child(node.then), otherwise = child(node.otherwise);
    return (lookup) => when(lookup) === 0 ? otherwise(lookup) : then(lookup);
  }
  throw invalid();
}

export interface FormulaEvaluation {
  readonly values: Readonly<Record<string, number>>;
  readonly recalculated: readonly string[];
}

export function compileFormulas(inputs: readonly string[], definitions: readonly FormulaDefinition[]) {
  if (inputs.length + definitions.length > MAX_VARIABLES) throw new CadError('RESOURCE_LIMIT', 'Formula variable limit exceeded.');
  const inputIds = new Set<string>();
  for (const id of inputs) {
    if (!isFormulaIdentifier(id) || inputIds.has(id)) throw new CadError('INVALID_FORMULA', 'Invalid or duplicate input identifier.');
    inputIds.add(id);
  }
  const formulas = new Map<string, { readonly dependencies: readonly string[]; readonly evaluate: Evaluate }>();
  const budget = { remaining: MAX_EXPRESSION_NODES };
  for (const { id, purpose, source, expression } of definitions) {
    if (!isFormulaIdentifier(id) || inputIds.has(id) || formulas.has(id) ||
      typeof purpose !== 'string' || !purpose.trim() || purpose.length > 500 ||
      typeof source !== 'string' || !source.trim() || source.length > 500) {
      throw new CadError('INVALID_FORMULA', 'A unique formula identifier, purpose and source are required.');
    }
    const dependencies = new Set<string>();
    const evaluate = compileExpression(expression, id, dependencies, budget, 0);
    formulas.set(id, { dependencies: [...dependencies], evaluate });
  }

  const sorted: string[] = [];
  const visiting = new Set<string>();
  const complete = new Set<string>();
  function visit(id: string): void {
    if (inputIds.has(id) || complete.has(id)) return;
    if (visiting.has(id)) throw new CadError('CYCLIC_DEPENDENCY', 'Formula dependencies include a cycle.', id);
    const formula = formulas.get(id);
    if (!formula) throw new CadError('UNKNOWN_VARIABLE', 'Formula refers to an undeclared variable.', id);
    visiting.add(id);
    for (const dependency of formula.dependencies) visit(dependency);
    visiting.delete(id);
    complete.add(id);
    sorted.push(id);
  }
  for (const id of formulas.keys()) visit(id);

  return {
    order: Object.freeze([...sorted]),
    dependencies: Object.freeze(Object.fromEntries(sorted.map((id) =>
      [id, Object.freeze([...formulas.get(id)!.dependencies])]))),
    createSession() {
      let previous = new Map<string, number>();
      return {
        evaluate(data: Readonly<Record<string, number>>): FormulaEvaluation {
          for (const key of Object.keys(data)) {
            if (!inputIds.has(key)) throw new CadError('INVALID_INPUT', 'Unexpected formula input.', key);
          }
          const next = new Map<string, number>();
          const changed = new Set<string>();
          for (const id of inputIds) {
            if (!Object.hasOwn(data, id)) throw new CadError('INVALID_INPUT', 'Required formula input is missing.', id);
            const value = checkedNumber(data[id], id, 'INVALID_INPUT');
            next.set(id, value);
            if (previous.get(id) !== value) changed.add(id);
          }
          const recalculated: string[] = [];
          for (const id of sorted) {
            const formula = formulas.get(id)!;
            const cached = previous.get(id);
            if (cached !== undefined && !formula.dependencies.some((dependency) => changed.has(dependency))) {
              next.set(id, cached);
              continue;
            }
            const value = formula.evaluate((name) => next.get(name)!);
            next.set(id, value);
            if (cached !== value) changed.add(id);
            recalculated.push(id);
          }
          previous = next;
          return { values: Object.freeze(Object.fromEntries(next)), recalculated };
        },
      };
    },
  };
}
