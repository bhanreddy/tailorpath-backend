import { z } from 'zod';
import { id, pagination } from '../identity/http.js';

const text = (limit: number) => z.string().trim().min(1).max(limit);
const note = text(2000).optional();
const name = text(120);
const unit = z.enum(['in','cm','mm']);
const version = z.number().int().positive();
const dateTime = z.iso.datetime({ offset: true });
const date = z.iso.date();
const minor = z.string().regex(/^(0|[1-9][0-9]{0,8})$/);
const positiveMinor = minor.refine((value) => value !== '0', 'Enter an amount greater than zero.');
const quantity = z.string().regex(/^([0-9]{1,8})(\.[0-9]{1,3})?$/);
const measureValue = z.string().regex(/^([0-9]{1,4}(\.[0-9]{1,4})?|([0-9]{1,3} )?[0-9]{1,2}\/[0-9]{1,2})$/);
export const permissions = ['customers','measurements','orders','production','assignments','calendar','inventory','finance','settings','designs'] as const;
export const stages = ['measurement_pending','confirmed','cutting','stitching','embroidery','trial_ready','trial_completed','alteration','quality_check','ready','delivered','on_hold','cancelled'] as const;
const assignmentStage = z.enum(['cutting','stitching','embroidery','alteration','finishing']);
const materialUnit = z.enum(['meters','piece','pack','kg','liters','spool','set','cone','roll','box']);

export const settings = z.strictObject({ name, city:name, pin:z.string().regex(/^[1-9][0-9]{5}$/),
  unit, invoicePrefix:z.string().regex(/^[A-Z0-9-]{2,16}$/), taxBps:z.number().int().min(0).max(2800).default(0),
  publicDescription:note, internalAlerts:z.boolean().default(true), locale:z.enum(['en','hi','te','ta','kn','ml']).default('en'), publicListed:z.boolean().default(false) });
const customer = z.strictObject({ name, phone:z.string().regex(/^\+[1-9][0-9]{7,14}$/), email:z.email().max(254).optional(),
  locality:text(180).optional(), notes:note, preferences:z.strictObject({ fit:text(120).optional(), contact:text(40).optional() }).optional() });
export const newCustomer = customer;
export const changeCustomer = z.union([customer.extend({ version }),z.strictObject({ action:z.literal('archive'),version })]);
export const search = pagination.extend({ search:z.string().trim().min(1).max(100).optional() });
const fieldKey = z.string().regex(/^[a-z][a-z0-9_]{0,39}$/);
const bound = z.string().regex(/^[0-9]{1,4}(\.[0-9]{1,4})?$/);
export const template = z.strictObject({ garmentTypeId:id, previousId:id.optional(), name, unit,
  fields:z.array(z.strictObject({ key:fieldKey,label:name,required:z.boolean(),min:bound,max:bound })
    .refine((field) => Number(field.min) > 0 && Number(field.max) >= Number(field.min), 'Check the field range.'))
    .min(1).max(60).refine((fields) => new Set(fields.map((field) => field.key)).size === fields.length, 'Measurement keys must be unique.') });
export const measurement = z.strictObject({ templateId:id, label:name, unit, measuredOn:date,
  values:z.record(fieldKey,measureValue).refine((values) => Object.keys(values).length >= 1 && Object.keys(values).length <= 60),
  notes:note, changeNote:note });
export const reviseMeasurement = measurement.extend({ version });
export const draft = z.strictObject({ customerId:id, parentId:id.optional(), priority:z.enum(['normal','urgent','express']), dueAt:dateTime, notes:note,
  garments:z.array(z.strictObject({ garmentTypeId:id, measurementVersionId:id.optional(), designId:id.optional(), title:name.optional(),
    quantity:z.number().int().min(1).max(100), fabric:text(480).optional(), instructions:note, fit:text(120).optional(),
    widthMm:z.number().int().min(1).max(5000).optional(), workflow:z.enum(['standard','no_trial','alteration']).optional(),
    customization:z.strictObject({ neckline:text(100).optional(), sleeves:text(100).optional(), lining:text(100).optional() }).optional(),
    additionsMinor:minor.optional(), discountMinor:minor.optional() })).min(1).max(40) });
export const confirm = z.strictObject({ version });
export const stage = z.strictObject({ version, stage:z.enum(stages), reason:note, measurementVersionId:id.optional() });
export const assignment = z.strictObject({ staffId:id, stage:assignmentStage, dueAt:dateTime.optional() });
export const stock = z.strictObject({ name, category:text(60), unit:materialUnit, reorder:quantity });
export const stockMove = z.discriminatedUnion('operation',[
  z.strictObject({ operation:z.enum(['purchase','adjustment_in']), quantity, unitMinor:minor, reason:note }),
  z.strictObject({ operation:z.enum(['adjustment_out','wastage']), quantity, reason:text(1000) }),
  z.strictObject({ operation:z.enum(['reserve','release','consume_order']), quantity, orderId:id, garmentId:id, reason:note }),
]);
export const custody = z.discriminatedUnion('operation',[
  z.strictObject({ operation:z.literal('receive'), quantity, name, unit:materialUnit, condition:text(320), reason:note }),
  z.strictObject({ operation:z.literal('return'), quantity, materialId:id, reason:note }),
  z.strictObject({ operation:z.enum(['allocate','release','consume']), quantity, materialId:id,garmentId:id,reason:note }),
]);
export const receipt = z.union([z.strictObject({ amountMinor:positiveMinor, method:z.enum(['cash','upi','bank','other']), reference:text(120).optional() })
  .refine((value) => value.method === 'cash' || Boolean(value.reference), 'A transfer or payment reference is required.'),
  z.strictObject({ reversalId:id, reason:text(1000) })]);
export const procurement = z.strictObject({ stockId:id });
export const appointment = z.union([z.strictObject({ customerId:id, orderId:id.optional(), startsAt:dateTime,
  minutes:z.number().int().min(5).max(240), type:z.enum(['measurement','consultation','trial','delivery']), notes:note }),
  z.strictObject({ id,version,status:z.enum(['completed','missed','cancelled']) })]);
export const staff = z.union([z.strictObject({ name,userId:id.optional(), role:z.enum(['master_cutter','tailor','karigar','embroidery','finisher','manager']) }),
  z.strictObject({ id,active:z.boolean() })]);
export const expense = z.strictObject({ category:z.enum(['materials','wages','rent','utilities','machine_repair','other']),
  amountMinor:positiveMinor, date, description:text(500), orderId:id.optional(), paid:z.boolean() });
export const price = z.strictObject({ garmentTypeId:id, amountMinor:minor });
export const design = z.union([z.strictObject({ name, description:text(1000), garmentTypeId:id.optional() }), z.strictObject({ id })]);
export const range = z.strictObject({ start:date,end:date }).refine((range) => {
  const days = (Date.parse(range.end) - Date.parse(range.start)) / 86400000;
  return days >= 0 && days <= 366;
}, 'Choose a date range of up to one year.');

export const document = z.union([
  z.strictObject({ kind:z.literal('payment_receipt'),receiptId:id }),
  z.strictObject({ kind:z.enum(['order_statement','final_bill']) }),
]);

export const quote = z.discriminatedUnion('action',[
  z.strictObject({action:z.literal('create'),terms:text(2000),validDays:z.number().int().min(1).max(90)}),
  z.strictObject({action:z.literal('share'),quoteId:id,version}),
  z.strictObject({action:z.enum(['accept','reject']),quoteId:id,version,note:text(1000)}),
]);
