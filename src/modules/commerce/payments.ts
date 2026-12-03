import { createHash } from 'node:crypto';
import { z } from 'zod';
import { env } from '../../config/env.js';
import { UnauthorizedError } from '../../core/errors.js';
import type { DatabaseClient } from '../../database/pool.js';
import { RazorpayAdapter,razorpayPayment,razorpayRefund } from '../../integrations/registry.js';

export function configuredRazorpay() {
  if (env.PAYMENT_PROVIDER!=='razorpay' || !env.RAZORPAY_KEY_ID || !env.RAZORPAY_KEY_SECRET || !env.RAZORPAY_WEBHOOK_SECRET) return null;
  return new RazorpayAdapter(env.RAZORPAY_KEY_ID,env.RAZORPAY_KEY_SECRET,env.RAZORPAY_WEBHOOK_SECRET);
}

const jobPayment=z.object({ id:z.uuid(),amountMinor:z.string(),currency:z.literal('INR'),receipt:z.string(),create:z.boolean(),
  startedAt:z.string(),
});
type PaymentReader=Pick<RazorpayAdapter,'createPaymentIntent'|'findOrder'|'fetchOrderPayments'|'fetchPayment'|'verifyCheckoutSignature'>;

export async function prepareRazorpayOrder(db:DatabaseClient,id:string,provider:PaymentReader) {
  const row=(await db.query<{ data:unknown }>('SELECT public.commerce_claim_intent($1) AS data',[id])).rows[0]?.data;
  if (!row) return;
  const input=jobPayment.parse(row);
  let providerId:string;
  if (input.create) {
    const result=await provider.createPaymentIntent({ internalPaymentId:id,amountMinor:Number(input.amountMinor),currency:input.currency,
      receipt:input.receipt,notes:{ tailorpath_payment_id:id },
    });
    providerId=result.providerOrderId;
  } else {
    const recovered=await provider.findOrder(input.receipt);
    if (!recovered) {
      if (Date.now()-Date.parse(input.startedAt)<120_000) throw new Error('Provider order is awaiting receipt reconciliation.');
      await db.query("SELECT public.commerce_unresolved_intent($1,'Provider outcome could not be recovered by receipt.')",[id]);
      return;
    }
    if (String(recovered.amount)!==input.amountMinor || recovered.currency!==input.currency) {
      await db.query("SELECT public.commerce_unresolved_intent($1,'Provider order found with mismatched commercial terms.')",[id]);
      return;
    }
    providerId=recovered.id;
  }
  const { rows }=await db.query<{ ok:boolean }>('SELECT public.commerce_attach_intent($1,$2,$3,$4) AS ok',
    [id,providerId,input.amountMinor,input.currency]);
  if (!rows[0]?.ok) throw new Error('The provider order could not be attached to the checkout.');
}

export async function applyAuthoritativePayment(db:DatabaseClient,payment:z.output<typeof razorpayPayment>) {
  if (payment.status!=='captured' || !payment.order_id) return { state:'pending' };
  const { rows }=await db.query<{ state:string }>('SELECT public.commerce_apply_capture($1,$2,$3,$4) AS state',
    [payment.order_id,payment.id,String(payment.amount),payment.currency]);
  return rows[0] ?? { state:'pending' };
}

export async function verifyCheckoutPayment(db:DatabaseClient,provider:PaymentReader,orderRef:string,callback?:{ paymentId:string;signature:string }) {
  if (callback) {
    if (!provider.verifyCheckoutSignature(orderRef,callback.paymentId,callback.signature)) {
      throw new UnauthorizedError('Payment callback verification failed.');
    }
    const payment=await provider.fetchPayment(callback.paymentId);
    if (payment.order_id!==orderRef) throw new UnauthorizedError('The payment does not match this checkout.');
    return applyAuthoritativePayment(db,payment);
  }
  const payments=await provider.fetchOrderPayments(orderRef);
  let state='pending';
  for (const payment of payments) {
    if (payment.order_id!==orderRef) continue;
    const result=await applyAuthoritativePayment(db,payment);
    if (state!=='confirmed' && result.state!=='pending') state=result.state;
  }
  return { state };
}

const webhook=z.object({
  event:z.string().max(120),payload:z.object({ payment:z.object({ entity:z.unknown() }).optional(),
    refund:z.object({ entity:z.unknown() }).optional() }),
});
export async function acceptPaymentWebhook(db:DatabaseClient,provider:RazorpayAdapter,body:Buffer,id:string,signature:string) {
  if (!provider.verifyWebhookSignature(body,signature)) throw new UnauthorizedError('Invalid payment webhook signature.');
  const event=webhook.parse(JSON.parse(body.toString('utf8')));
  const payment=razorpayPayment.safeParse(event.payload.payment?.entity);
  const refund=razorpayRefund.safeParse(event.payload.refund?.entity);
  const normalized=refund.success ? { refundId:refund.data.id,paymentId:refund.data.payment_id,
    amountMinor:refund.data.amount,currency:refund.data.currency || null,status:refund.data.status,
  } : payment.success ? { paymentId:payment.data.id,orderId:payment.data.order_id,
    amountMinor:payment.data.amount,currency:payment.data.currency,status:payment.data.status,
  } : {};
  await db.query('SELECT public.commerce_receive_webhook($1,$2,$3,$4,$5)',
    ['razorpay',id,event.event,createHash('sha256').update(body).digest('hex'),normalized]);
}

const refundJob=z.object({ id:z.uuid(),providerRefundId:z.string().nullable(),providerPaymentId:z.string(),amountMinor:z.string(),currency:z.literal('INR') });
export async function executeRefund(db:DatabaseClient,id:string,provider:Pick<RazorpayAdapter,'initiateRefund'|'fetchRefund'|'fetchPayment'>) {
  const raw=(await db.query<{ data:unknown }>('SELECT public.commerce_refund_job($1) AS data',[id])).rows[0]?.data;
  if (!raw) return;
  const task=refundJob.parse(raw);
  const refund=task.providerRefundId ? await provider.fetchRefund(task.providerRefundId)
    : (await provider.initiateRefund({ providerPaymentId:task.providerPaymentId,amountMinor:Number(task.amountMinor),idempotencyKey:task.id })).refund;
  const currency=refund.currency || (await provider.fetchPayment(task.providerPaymentId)).currency;
  const { rows }=await db.query<{ state:string }>('SELECT public.commerce_record_refund($1,$2,$3,$4,$5,$6) AS state',
    [id,refund.id,refund.payment_id,String(refund.amount),currency,refund.status]);
  if (rows[0]?.state==='processing') throw new Error('The refund is awaiting provider confirmation.');
}
