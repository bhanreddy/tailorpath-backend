export type CadErrorCode =
  | 'INVALID_MEASUREMENT' | 'INVALID_GEOMETRY' | 'DEGENERATE_GEOMETRY'
  | 'SELF_INTERSECTION' | 'INVALID_OFFSET' | 'INVALID_FORMULA'
  | 'UNKNOWN_VARIABLE' | 'CYCLIC_DEPENDENCY' | 'RESOURCE_LIMIT' | 'INVALID_INPUT'
  | 'PRODUCTION_BLOCKED';

export class CadError extends Error {
  constructor(readonly code: CadErrorCode, message: string, readonly entityId?: string) {
    super(message);
    this.name = 'CadError';
  }
}
