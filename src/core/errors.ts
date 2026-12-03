export type ErrorCode =
  | 'UNAUTHORIZED'
  | 'FORBIDDEN'
  | 'ADMIN_MFA_REQUIRED'
  | 'ADMIN_STEP_UP_REQUIRED'
  | 'ADMIN_SESSION_INACTIVE'
  | 'NOT_FOUND'
  | 'CONFLICT'
  | 'VALIDATION_ERROR'
  | 'INSUFFICIENT_STOCK'
  | 'UNSERVICEABLE_ADDRESS'
  | 'INVALID_STATE_TRANSITION'
  | 'IDEMPOTENCY_CONFLICT'
  | 'RATE_LIMITED'
  | 'SERVICE_UNAVAILABLE'
  | 'INTERNAL_ERROR';

export interface ValidationDetail {
  path: string;
  message: string;
}

export class AppError extends Error {
  public readonly statusCode: number;
  public readonly code: ErrorCode;
  public readonly details?: ValidationDetail[];
  public readonly isOperational: boolean;

  constructor(params: {
    statusCode: number;
    code: ErrorCode;
    message: string;
    details?: ValidationDetail[];
    isOperational?: boolean;
    cause?: unknown;
  }) {
    super(params.message, { cause: params.cause });
    this.name = new.target.name;
    this.statusCode = params.statusCode;
    this.code = params.code;
    this.details = params.details;
    this.isOperational = params.isOperational ?? true;
  }
}

export class UnauthorizedError extends AppError {
  constructor(message = 'Authentication required.') {
    super({ statusCode: 401, code: 'UNAUTHORIZED', message });
  }
}

export class ForbiddenError extends AppError {
  constructor(message = 'You do not have permission to perform this action.') {
    super({ statusCode: 403, code: 'FORBIDDEN', message });
  }
}

export class NotFoundError extends AppError {
  constructor(message = 'Requested resource was not found.') {
    super({ statusCode: 404, code: 'NOT_FOUND', message });
  }
}

export class ConflictError extends AppError {
  constructor(message: string, code: ErrorCode = 'CONFLICT') {
    super({ statusCode: 409, code, message });
  }
}

export class ValidationError extends AppError {
  constructor(details: ValidationDetail[], message = 'Request validation failed.') {
    super({ statusCode: 422, code: 'VALIDATION_ERROR', message, details });
  }
}

export class ServiceUnavailableError extends AppError {
  constructor(message = 'Service dependency temporarily unavailable.') {
    super({ statusCode: 503, code: 'SERVICE_UNAVAILABLE', message });
  }
}
