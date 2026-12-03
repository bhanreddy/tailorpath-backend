import { z } from 'zod';
import { id } from '../identity/http.js';

export const machineClass=z.enum(['domestic','industrial','embroidery','overlock','motor_electrical','computerized']);
const serviceClass=z.union([machineClass,z.literal('all')]);
export const brand=z.string().trim().min(1).max(65);
export const text=z.string().trim().min(3).max(1200);
export const exactMoment=z.iso.datetime({offset:true});
export const minor=z.string().regex(/^(0|[1-9]\d{0,9})$/);
export const pin=z.string().regex(/^[1-9]\d{5}$/);
export const issue=z.string().trim().min(8).max(1000);
const short=z.string().trim().min(2).max(100);
const shortList=z.array(short).max(20).default([]);
const slug=z.string().regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/).max(80);
export const saveMachine=z.strictObject({ productId:id.nullish(),nickname:short,brand,model:short.nullish(),machineClass,
  purchasedOn:z.iso.date().nullish(),serialNumber:z.string().trim().max(120).nullish(),warranty:z.string().trim().max(400).nullish() });
export const appointmentQuery=z.strictObject({ addressId:id,brand,machineClass,day:z.iso.date() });
export const newBooking=z.strictObject({ serviceId:id,addressId:id,machineId:id.optional(),brand:brand.optional(),model:short.optional(),
  machineClass:machineClass.optional(),issue,start:exactMoment,priceToken:z.string().regex(/^[a-f0-9]{64}$/) })
  .refine((body)=>!!body.machineId || (!!body.brand && !!body.machineClass),'Select or enter a machine.');
export const bookingAction=z.discriminatedUnion('action',[
  z.strictObject({ action:z.enum(['accept','travel']) }),
  z.strictObject({ action:z.enum(['decline','cancel','no-show']),reason:text }),
  z.strictObject({ action:z.enum(['reschedule','follow-up']),reason:text,start:exactMoment,technicianId:id.optional() }),
]);
export const inspection=z.strictObject({ diagnosis:issue,condition:z.enum(['operable','intermittent','inoperable','unsafe']),
  faults:shortList,observations:text,repairPossible:z.boolean(),followUp:z.boolean(),
  estimatedMinutes:z.number().int().min(5).max(2880),checks:shortList });
export const submitQuote=z.strictObject({ lines:z.array(z.discriminatedUnion('kind',[
  z.strictObject({ kind:z.enum(['labor','consumable']),description:short,quantity:z.number().int().min(1).max(1000),unitMinor:minor }),
  z.strictObject({ kind:z.literal('spare_part'),partId:id,quantity:z.number().int().min(1).max(1000) }),
])).min(1).max(25), discountMinor:minor.default('0'),validHours:z.number().int().min(1).max(72),
  estimatedMinutes:z.number().int().min(5).max(2880),terms:z.string().trim().min(3).max(1200) });
export const quoteAnswer=z.discriminatedUnion('action',[
  z.strictObject({ action:z.literal('approve'),version:z.number().int().positive(),totalMinor:minor }),
  z.strictObject({ action:z.enum(['reject','clarification']),version:z.number().int().positive(),reason:text }),
]);
export const workAction=z.discriminatedUnion('action',[
  z.strictObject({ action:z.enum(['start','confirm']) }),
  z.strictObject({ action:z.literal('pause'),notes:text }),
  z.strictObject({ action:z.literal('report'),outcome:z.enum(['repaired','inspection_only','unrepairable']),notes:text,checks:shortList,
    installedPartIds:z.array(id).max(25).default([]) }),
]);
export const feedback=z.discriminatedUnion('action',[
  z.strictObject({ action:z.literal('review'),rating:z.number().int().min(1).max(5),message:text.optional() }),
  z.strictObject({ action:z.literal('dispute'),reason:z.enum(['safety','quality','billing','no_show','damage','other']),message:text }),
]);
export const calendar=z.discriminatedUnion('action',[
  z.strictObject({ action:z.literal('window'),date:z.iso.date().optional(),weekday:z.number().int().min(1).max(7).optional(),
    starts:z.string().regex(/^(?:[01]\d|2[0-3]):[0-5]\d$/),ends:z.string().regex(/^(?:[01]\d|2[0-3]):[0-5]\d$/),available:z.boolean().default(true) }),
  z.strictObject({ action:z.literal('block'),from:exactMoment,to:exactMoment,reason:text }),
  z.strictObject({ action:z.enum(['remove-window','remove-block']),id }),
]).refine((value)=>value.action!=='window' || ((!!value.date!==!!value.weekday) && value.starts<value.ends),'Choose a valid dated or recurring window.')
  .refine((value)=>value.action!=='block' || Date.parse(value.to)>Date.parse(value.from),'A block must end after it starts.');
const policy=z.strictObject({ payment:z.enum(['inspection','fixed','no_charge']),assignment:z.enum(['acceptance','automatic']),
  bufferMinutes:z.number().int().min(0).max(180),offerMinutes:z.number().int().min(5).max(120).default(15),
  cancellationHours:z.number().int().min(0).max(168),rescheduleLimit:z.number().int().min(0).max(5),
  includes:shortList,excludes:shortList,checklist:shortList });
export const settings=z.discriminatedUnion('kind',[
  z.strictObject({ kind:z.literal('category'),slug,name:short,description:text,active:z.boolean(),sortOrder:z.number().int().min(0).max(10000) }),
  z.strictObject({ kind:z.literal('service'),categoryId:id,slug,name:short,description:text,active:z.boolean(),machineClass:serviceClass,
    minutes:z.number().int().min(15).max(720),warrantyDays:z.number().int().min(0).max(730),brands:shortList,policy }),
  z.strictObject({ kind:z.literal('price'),serviceId:id.nullish(),categoryId:id.nullish(),pinPrefix:z.string().regex(/^[1-9]\d{0,5}$/).nullish(),
    city:short.nullish(),machineClass:serviceClass.nullish(),visitMinor:minor,baseMinor:minor,taxBps:z.number().int().min(0).max(2800),
    priority:z.number().int().min(0).max(10000),from:exactMoment,until:exactMoment.nullish() }),
  z.strictObject({ kind:z.literal('pin'),serviceId:id,pin,enabled:z.boolean() }),
  z.strictObject({ kind:z.literal('technician'),userId:id,displayName:short,bio:text.optional(),years:z.number().int().min(0).max(70),
    active:z.boolean(),organizationId:id.nullish(),languages:shortList,capacity:z.number().int().min(1).max(24) }),
  z.strictObject({ kind:z.literal('coverage'),technicianId:id,pin,city:short,active:z.boolean() }),
  z.strictObject({ kind:z.literal('skill'),technicianId:id,categoryId:id,brand,approved:z.boolean(),proficiency:z.enum(['trainee','certified','master']) }),
  z.strictObject({ kind:z.literal('part'),offerId:id,inventoryId:id,productId:id.nullish(),brand,machineClass,active:z.boolean() }),
]);
