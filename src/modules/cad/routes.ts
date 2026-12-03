import { Router, type Request, type Response } from 'express';
import { z } from 'zod';
import { NotFoundError } from '../../core/errors.js';
import { sendSuccess } from '../../core/http.js';
import { openApiRegistry } from '../../core/openapi.js';
import { validateRequest } from '../../middleware/validate.js';
import {
  calculatePrincessBlousePattern,
  calculateStraightKurtiPattern,
  PrincessBlouseInputSchema,
  StraightKurtiInputSchema,
} from './engine.js';

const TemplateCodeParamsSchema = z.object({
  code: z.enum(['princess_blouse_v1', 'straight_kurti_v1', 'classic_shirt_v1']),
});

const PreviewBodySchema = z.object({
  measurementsCm: z.record(z.string(), z.number()),
});

openApiRegistry.registerPath({
  method: 'get',
  path: '/cad/templates',
  tags: ['CAD'],
  summary: 'List versioned parametric cutting templates with verification metadata',
  responses: {
    200: { description: 'Available parametric templates' },
  },
});

openApiRegistry.registerPath({
  method: 'post',
  path: '/cad/templates/{code}/preview',
  tags: ['CAD'],
  summary: 'Compute deterministic parametric garment pattern geometry & fabric estimate',
  request: {
    params: TemplateCodeParamsSchema,
    body: {
      content: {
        'application/json': { schema: PreviewBodySchema },
      },
    },
  },
  responses: {
    200: { description: 'Calculated pattern geometry pieces and fabric estimate' },
    422: { description: 'Measurement bounds validation failure' },
  },
});

const TEMPLATE_CATALOG = [
  {
    code: 'princess_blouse_v1',
    name: 'Princess Cut Saree Blouse',
    garmentCategory: 'blouse',
    formulaSpecVersion: 'tp-blouse-1.0.0',
    verificationStatus: 'experimental' as const,
  },
  {
    code: 'straight_kurti_v1',
    name: 'Straight Cut Kurti',
    garmentCategory: 'kurti',
    formulaSpecVersion: 'tp-kurti-1.0.0',
    verificationStatus: 'experimental' as const,
  },
  {
    code: 'classic_shirt_v1',
    name: 'Tailored Formal Shirt',
    garmentCategory: 'shirt',
    formulaSpecVersion: 'tp-shirt-0.9.0-exp',
    verificationStatus: 'experimental' as const,
  },
];

export function createCadRouter(): Router {
  const router = Router();

  router.get('/templates', (req: Request, res: Response) => {
    sendSuccess(req, res, TEMPLATE_CATALOG);
  });

  router.post(
    '/templates/:code/preview',
    validateRequest({ params: TemplateCodeParamsSchema, body: PreviewBodySchema }),
    (req: Request, res: Response) => {
      const { code } = req.params as z.infer<typeof TemplateCodeParamsSchema>;
      const { measurementsCm } = req.body as z.infer<typeof PreviewBodySchema>;

      if (code === 'princess_blouse_v1') {
        const parsed = PrincessBlouseInputSchema.safeParse(measurementsCm);
        if (!parsed.success) {
          throw parsed.error;
        }
        sendSuccess(req, res, calculatePrincessBlousePattern(parsed.data));
        return;
      }

      if (code === 'straight_kurti_v1') {
        const parsed = StraightKurtiInputSchema.safeParse(measurementsCm);
        if (!parsed.success) {
          throw parsed.error;
        }
        sendSuccess(req, res, calculateStraightKurtiPattern(parsed.data));
        return;
      }

      throw new NotFoundError(
        `Template ${code} is currently marked experimental and awaiting pattern-maker validation before API preview.`
      );
    }
  );

  return router;
}
