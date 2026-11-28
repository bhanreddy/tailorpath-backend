import { createHmac } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import { parseEnv } from '../../src/config/env.js';
import { RazorpayAdapter } from '../../src/integrations/registry.js';

describe('Security & Production Fail-Closed Guards', () => {
  it('rejects sandbox payment mode, localhost CORS, and missing secrets when NODE_ENV=production', () => {
    expect(() =>
      parseEnv({
        NODE_ENV: 'production',
        PAYMENT_PROVIDER: 'sandbox',
      })
    ).toThrow(/Invalid environment configuration/);

    expect(() =>
      parseEnv({
        NODE_ENV: 'production',
        DATABASE_URL: 'postgresql://u:p@db.example.com:5432/postgres',
        SUPABASE_URL: 'https://proj.supabase.co',
        SUPABASE_ANON_KEY: 'anon-key',
        SUPABASE_SERVICE_ROLE_KEY: 'service-key',
        SUPABASE_JWKS_URL: 'https://proj.supabase.co/auth/v1/.well-known/jwks.json',
        PAYMENT_PROVIDER: 'razorpay',
        RAZORPAY_KEY_ID: 'rzp_live_123',
        RAZORPAY_KEY_SECRET: 'rzp_sec_123',
        RAZORPAY_WEBHOOK_SECRET: 'whsec_123',
        CORS_ALLOWED_ORIGINS: 'http://localhost:8081',
      })
    ).toThrow(/CORS_ALLOWED_ORIGINS/);
  });

  it('verifies Razorpay HMAC-SHA256 webhook signatures strictly against raw bytes', () => {
    const secret = 'whsec_test_1234567890';
    const adapter = new RazorpayAdapter('rzp_key', 'rzp_sec', secret);
    const rawBody = Buffer.from('{"event":"payment.captured","payload":{"id":"pay_123"}}', 'utf8');
    const validSig = createHmac('sha256', secret).update(rawBody).digest('hex');

    expect(adapter.verifyWebhookSignature(rawBody, validSig)).toBe(true);
    expect(adapter.verifyWebhookSignature(rawBody, '0'.repeat(validSig.length))).toBe(false);
    expect(adapter.verifyWebhookSignature(Buffer.from('tampered', 'utf8'), validSig)).toBe(false);
  });
});
