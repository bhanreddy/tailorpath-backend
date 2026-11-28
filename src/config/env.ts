import 'dotenv/config';
import { z } from 'zod';

const envSchema = z
  .object({
    NODE_ENV: z.enum(['development', 'test', 'production']).default('development'),
    PORT: z.coerce.number().int().min(1).max(65535).default(4000),
    APP_VERSION: z.string().min(1).default('0.1.0'),
    GIT_SHA: z.string().min(1).default('dev'),

    DATABASE_URL: z.string().optional(),
    SUPABASE_URL: z.string().url().optional(),
    SUPABASE_ANON_KEY: z.string().min(1).optional(),
    SUPABASE_SERVICE_ROLE_KEY: z.string().min(1).optional(),
    SUPABASE_JWT_SECRET: z.string().min(16).optional(),
    SUPABASE_JWKS_URL: z.string().url().optional(),

    CORS_ALLOWED_ORIGINS: z.string().default('http://localhost:8081,http://localhost:19006'),
    RATE_LIMIT_WINDOW_MS: z.coerce.number().int().positive().default(60_000),
    RATE_LIMIT_MAX: z.coerce.number().int().positive().default(120),

    PAYMENT_PROVIDER: z.enum(['sandbox', 'razorpay']).default('sandbox'),
    RAZORPAY_KEY_ID: z.string().optional(),
    RAZORPAY_KEY_SECRET: z.string().optional(),
    RAZORPAY_WEBHOOK_SECRET: z.string().optional(),

    LOGISTICS_PROVIDER: z.enum(['sandbox', 'shiprocket']).default('sandbox'),
    MAPS_PROVIDER: z.enum(['sandbox', 'google']).default('sandbox'),
    WHATSAPP_PROVIDER: z.enum(['sandbox', 'meta']).default('sandbox'),
    EMAIL_PROVIDER: z.enum(['sandbox', 'resend']).default('sandbox'),
    FCM_PROJECT_ID: z.string().regex(/^[a-z][a-z0-9-]{4,29}$/).optional(),

    SENTRY_DSN: z.string().optional(),
    LOG_LEVEL: z.enum(['fatal', 'error', 'warn', 'info', 'debug', 'trace', 'silent']).default('info'),
  })
  .superRefine((val, ctx) => {
    if (val.NODE_ENV === 'production') {
      const requiredInProd: Array<keyof typeof val> = [
        'DATABASE_URL',
        'SUPABASE_URL',
        'SUPABASE_ANON_KEY',
        'SUPABASE_SERVICE_ROLE_KEY',
      ];
      for (const key of requiredInProd) {
        if (!val[key]) {
          ctx.addIssue({
            code: 'custom',
            path: [key],
            message: `${key} is required in production`,
          });
        }
      }
      if (!val.SUPABASE_JWKS_URL && !val.SUPABASE_JWT_SECRET) {
        ctx.addIssue({
          code: 'custom',
          path: ['SUPABASE_JWKS_URL'],
          message: 'Either SUPABASE_JWKS_URL or SUPABASE_JWT_SECRET must be set in production',
        });
      }
      if (val.PAYMENT_PROVIDER === 'sandbox') {
        ctx.addIssue({
          code: 'custom',
          path: ['PAYMENT_PROVIDER'],
          message: 'PAYMENT_PROVIDER=sandbox is prohibited in production',
        });
      }
      if (val.PAYMENT_PROVIDER === 'razorpay' && (!val.RAZORPAY_KEY_ID || !val.RAZORPAY_KEY_SECRET || !val.RAZORPAY_WEBHOOK_SECRET)) {
        ctx.addIssue({
          code: 'custom',
          path: ['RAZORPAY_WEBHOOK_SECRET'],
          message: 'Razorpay credentials and webhook secret are required in production',
        });
      }
      const origins = val.CORS_ALLOWED_ORIGINS.split(',')
        .map((o) => o.trim())
        .filter(Boolean);
      if (origins.length === 0 || origins.some((o) => o === '*' || /localhost|127\.0\.0\.1/.test(o))) {
        ctx.addIssue({
          code: 'custom',
          path: ['CORS_ALLOWED_ORIGINS'],
          message: 'Production CORS_ALLOWED_ORIGINS must contain explicit non-localhost origins and never wildcard *',
        });
      }
    }
  });

export type AppEnv = z.infer<typeof envSchema>;

export function parseEnv(raw: NodeJS.ProcessEnv = process.env): AppEnv {
  const result = envSchema.safeParse(raw);
  if (!result.success) {
    const formatted = result.error.issues
      .map((issue) => `${issue.path.join('.') || 'env'}: ${issue.message}`)
      .join('; ');
    throw new Error(`Invalid environment configuration: ${formatted}`);
  }
  return result.data;
}

export const env: AppEnv = parseEnv();

export function getAllowedOrigins(config: AppEnv = env): string[] {
  return config.CORS_ALLOWED_ORIGINS.split(',')
    .map((origin) => origin.trim())
    .filter(Boolean);
}
