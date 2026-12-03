import { createHmac, timingSafeEqual } from 'node:crypto';
import { z } from 'zod';
import { ServiceUnavailableError } from '../core/errors.js';
import { env } from '../config/env.js';
import type {
  GeocodingAdapter,
  LogisticsAdapter,
  MediaProcessingAdapter,
  NotificationChannelAdapter,
  PaymentGatewayAdapter,
  PaymentIntentInput,
  PayoutAdapter,
  StoreBillingAdapter,
} from './contracts.js';

export const razorpayPayment=z.object({
  id:z.string().regex(/^pay_[A-Za-z0-9]+$/),order_id:z.string().regex(/^order_[A-Za-z0-9]+$/).nullable(),
  amount:z.number().int().positive(),currency:z.string().length(3),status:z.enum(['created','authorized','captured','refunded','failed']),
});
const razorpayOrder=z.object({ id:z.string().regex(/^order_[A-Za-z0-9]+$/),amount:z.number().int().positive(),
  currency:z.string().length(3),receipt:z.string().nullable() });
export const razorpayRefund=z.object({
  id:z.string().regex(/^rfnd_[A-Za-z0-9]+$/),payment_id:z.string(),amount:z.number().int().positive(),
  currency:z.string().nullish(),status:z.enum(['pending','processed','failed']),
});

export class RazorpayAdapter implements PaymentGatewayAdapter {
  readonly providerName = 'razorpay';

  constructor(
    private readonly keyId: string,
    private readonly keySecret: string,
    private readonly webhookSecret: string
  ) {}

  private async send(path: string, method = 'GET', body?: unknown, extraHeaders?: Record<string,string>): Promise<unknown> {
    if (!this.keyId || !this.keySecret) throw new ServiceUnavailableError('Razorpay credentials are unavailable.');
    try {
      const result = await fetch('https://api.razorpay.com/v1'+path,{
        method,redirect:'error',signal:AbortSignal.timeout(8000),
        headers:{ Authorization:'Basic '+Buffer.from(this.keyId+':'+this.keySecret).toString('base64'),
          Accept:'application/json',...(body ? { 'Content-Type':'application/json' } : {}),...extraHeaders },
        body:body ? JSON.stringify(body) : undefined,
      });
      if (!result.ok) throw new Error('Provider operation did not complete.');
      return await result.json();
    } catch {
      throw new ServiceUnavailableError('Razorpay could not confirm this operation.');
    }
  }

  get publicKey() { return this.keyId; }

  async createPaymentIntent(input:PaymentIntentInput) {
    const providerOrder=razorpayOrder.parse(await this.send('/orders','POST',{
      amount:input.amountMinor,currency:input.currency,receipt:input.receipt,notes:input.notes ?? {},
      partial_payment:false,
    }));
    if (providerOrder.amount!==input.amountMinor || providerOrder.receipt!==input.receipt || providerOrder.currency!==input.currency) {
      throw new ServiceUnavailableError('Razorpay returned inconsistent order details.');
    }
    return { provider:this.providerName,providerOrderId:providerOrder.id,status:'created' as const };
  }

  async findOrder(receipt:string) {
    const params=new URLSearchParams({ receipt,count:'10' });
    const orders=z.object({ items:z.array(razorpayOrder) }).parse(await this.send('/orders?'+params));
    const matches=orders.items.filter((order) => order.receipt===receipt);
    if (matches.length>1) throw new ServiceUnavailableError('A receipt identified more than one provider order.');
    return matches[0] ?? null;
  }

  verifyCheckoutSignature(orderId:string,paymentId:string,signature:string) {
    const expected=createHmac('sha256',this.keySecret).update(orderId+'|'+paymentId).digest();
    return /^[0-9a-f]{64}$/i.test(signature) && timingSafeEqual(expected,Buffer.from(signature,'hex'));
  }

  async fetchPayment(id:string) {
    return razorpayPayment.parse(await this.send('/payments/'+encodeURIComponent(id)));
  }

  async fetchOrderPayments(orderId:string) {
    return z.object({ items:z.array(razorpayPayment) }).parse(
      await this.send('/orders/'+encodeURIComponent(orderId)+'/payments')
    ).items;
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

  async initiateRefund(input:{ providerPaymentId:string;amountMinor:number;idempotencyKey:string }) {
    const receipt='tp_'+input.idempotencyKey.replaceAll('-','');
    const refund=razorpayRefund.parse(await this.send('/payments/'+encodeURIComponent(input.providerPaymentId)+'/refund','POST',{
      amount:input.amountMinor,receipt,speed:'normal',
    },{ 'X-Refund-Idempotency':input.idempotencyKey }));
    return { providerRefundId:refund.id,refund };
  }

  async fetchRefund(id:string) {
    return razorpayRefund.parse(await this.send('/refunds/'+encodeURIComponent(id)));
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
