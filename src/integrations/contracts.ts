export interface PaymentIntentInput {
  internalPaymentId: string;
  amountMinor: number;
  currency: 'INR';
  receipt: string;
  notes?: Record<string, string>;
}

export interface PaymentIntentResult {
  provider: string;
  providerOrderId: string;
  status: 'created' | 'pending';
}

export interface PaymentGatewayAdapter {
  readonly providerName: string;
  createPaymentIntent(input: PaymentIntentInput): Promise<PaymentIntentResult>;
  verifyWebhookSignature(rawBody: Buffer, signatureHeader: string): boolean;
  initiateRefund(params: { providerPaymentId: string; amountMinor: number; idempotencyKey: string }): Promise<{ providerRefundId: string }>;
}

export interface PayoutAdapter {
  readonly providerName: string;
  createSettlementTransfer(params: {
    settlementId: string;
    beneficiaryRef: string;
    amountMinor: number;
    currency: 'INR';
  }): Promise<{ providerPayoutId: string; status: 'processing' | 'queued' }>;
}

export interface LogisticsAdapter {
  readonly providerName: string;
  checkServiceability(params: { originPin: string; destinationPin: string; weightGrams: number }): Promise<{
    serviceable: boolean;
    estimatedDays: number;
    codAvailable: boolean;
  }>;
  createShipment(params: { vendorOrderId: string; originPin: string; destinationPin: string }): Promise<{
    trackingNumber: string;
    labelUrl: string;
  }>;
}

export interface GeoPoint { lat: number; lng: number }

export type GeocodingResult = {
  items: (GeoPoint & { label: string; precision: string })[];
  attribution: string;
};

export interface GeocodingAdapter {
  readonly providerName: string;
  geocode(address: string): Promise<GeocodingResult>;
  autocomplete(query: string): Promise<GeocodingResult>;
  reverse(point: GeoPoint): Promise<GeocodingResult>;
  roadRoute(origin: GeoPoint, destination: GeoPoint): Promise<{
    roadDistanceMeters: number;
    estimatedTravelSeconds: number;
  } | null>;
}

export interface NotificationChannelAdapter {
  sendPush(params: { tokens: string[]; title: string; body: string; data?: Record<string, string> }): Promise<void>;
  sendEmail(params: { to: string; subject: string; html: string }): Promise<void>;
  sendWhatsAppTemplate(params: { toE164: string; templateName: string; variables: string[] }): Promise<void>;
}

export interface MediaProcessingAdapter {
  createUploadAsset(params: { sourcePath: string; mediaKind: 'video' | 'image' }): Promise<{ providerAssetId: string }>;
}

export interface StoreBillingAdapter {
  verifyReceipt(params: {
    channel: 'apple_iap' | 'google_play_billing';
    productId: string;
    receiptToken: string;
  }): Promise<{ valid: boolean; transactionId?: string }>;
}
