import { OpenAPIRegistry, OpenApiGeneratorV31, extendZodWithOpenApi } from '@asteasolutions/zod-to-openapi';
import { z } from 'zod';

extendZodWithOpenApi(z);

export const openApiRegistry = new OpenAPIRegistry();

openApiRegistry.registerComponent('securitySchemes', 'BearerAuth', {
  type: 'http',
  scheme: 'bearer',
  bearerFormat: 'JWT',
  description: 'Supabase access token JWT',
});

export const ApiErrorSchema = z
  .object({
    error: z.object({
      code: z.string(),
      message: z.string(),
      details: z
        .array(
          z.object({
            path: z.string(),
            message: z.string(),
          })
        )
        .optional(),
      requestId: z.string(),
    }),
  })
  .openapi('ApiError');

export function buildOpenApiDocument(appVersion = '0.1.0') {
  const generator = new OpenApiGeneratorV31(openApiRegistry.definitions);
  return generator.generateDocument({
    openapi: '3.1.0',
    info: {
      title: 'TailorPath API',
      version: appVersion,
      description:
        'Versioned REST API for TailorPath Marketplace, Sewing Machine Services, Tailor Studio ERP, Cutting CAD, Academy & Operations.',
    },
    servers: [{ url: '/api/v1', description: 'TailorPath API v1' }],
  });
}
