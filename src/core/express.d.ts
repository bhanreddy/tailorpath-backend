export interface AuthContext {
  userId: string;
  email?: string;
  roles: string[];
  permissions: string[];
  organizations: Array<{
    organizationId: string;
    orgType: string;
    memberRole: string;
    name: string;
    verificationStatus: string;
  }>;
  activeOrganizationId?: string;
  tokenExpiresAt?: number;
  sessionId?: string;
  assuranceLevel?: 'aal1' | 'aal2';
  lastTotpAt?: number;
}

declare global {
  namespace Express {
    interface Request {
      auth?: AuthContext;
      rawBody?: Buffer;
      validatedQuery?: Record<string, unknown>;
    }
  }
}

export {};
