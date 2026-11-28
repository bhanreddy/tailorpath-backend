import { createHmac, timingSafeEqual } from 'node:crypto';
import { env } from '../config/env.js';
import type {
  GeocodingAdapter,
  LogisticsAdapter,
  MediaProcessingAdapter,
  NotificationChannelAdapter,
  PaymentGatewayAdapter,
  PayoutAdapter,
  StoreBillingAdapter,
} from './contracts.js';

export class RazorpayAdapter implements PaymentGatewayAdapter {
  readonly providerName = 'razorpay';

  constructor(
    private readonly keyId: string,
    private readonly keySecret: string,
    private readonly webhookSecret: string
  ) {}

  async createPaymentIntent(): Promise<{ provider: string; providerOrderId: string; status: 'created' }> {
    throw new Error('Live Razorpay Orders API call requires active network credentials during Slice 3.');
  }

  verifyWebhookSignature(rawBody: Buffer, signatureHeader: string): boolean {
    if (!this.webhookSecret || !signatureHeader) {
      return false;
    }
    const expected = createHmac('sha256', this.webhookSecret).update(rawBody).digest('hex');
    const a = Buffer.from(expected, 'utf8');
    const b = Buffer.from(signatureHeader, 'utf8');
    if (a.length !== b.length) {
      return false;
    }
    return timingSafeEqual(a, b);
  }

  async initiateRefund(): Promise<{ providerRefundId: string }> {
    throw new Error('Live Razorpay Refunds API requires active network credentials during Slice 3.');
  }
}

export class SandboxPaymentGatewayAdapter implements PaymentGatewayAdapter {
  readonly providerName = 'sandbox';

  constructor(private readonly sandboxWebhookSecret = process.env['SANDBOX_WEBHOOK_SECRET'] ?? '') {}

  async createPaymentIntent(input: { internalPaymentId: string }): Promise<{
    provider: string;
    providerOrderId: string;
    status: 'created';
  }> {
    if (env.NODE_ENV === 'production') {
      throw new Error('SandboxPaymentGatewayAdapter cannot execute in production.');
    }
    return {
      provider: this.providerName,
      providerOrderId: `order_sbx_${input.internalPaymentId.slice(0, 8)}`,
      status: 'created',
    };
  }

  verifyWebhookSignature(rawBody: Buffer, signatureHeader: string): boolean {
    if (!this.sandboxWebhookSecret || !signatureHeader || env.NODE_ENV === 'production') {
      return false;
    }
    const expected = createHmac('sha256', this.sandboxWebhookSecret).update(rawBody).digest('hex');
    const a = Buffer.from(expected, 'utf8');
    const b = Buffer.from(signatureHeader, 'utf8');
    return a.length === b.length && timingSafeEqual(a, b);
  }

  async initiateRefund(): Promise<{ providerRefundId: string }> {
    throw new Error('Sandbox refund simulation is strictly restricted to test suites.');
  }
}

export interface IntegrationRegistry {
  paymentGateway: PaymentGatewayAdapter;
  payout?: PayoutAdapter;
  logistics?: LogisticsAdapter;
  geocoding?: GeocodingAdapter;
  notifications?: NotificationChannelAdapter;
  media?: MediaProcessingAdapter;
  storeBilling?: StoreBillingAdapter;
}

export function createIntegrationRegistry(): IntegrationRegistry {
  if (env.PAYMENT_PROVIDER === 'razorpay') {
    return {
      paymentGateway: new RazorpayAdapter(
        env.RAZORPAY_KEY_ID ?? '',
        env.RAZORPAY_KEY_SECRET ?? '',
        env.RAZORPAY_WEBHOOK_SECRET ?? ''
      ),
    };
  }
  return {
    paymentGateway: new SandboxPaymentGatewayAdapter(),
  };
}
