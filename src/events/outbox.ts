import type { DatabaseClient } from '../database/pool.js';

export interface OutboxEventInput {
  aggregateType: string;
  aggregateId: string;
  eventType: string;
  payload: Record<string, unknown>;
}

export async function recordOutboxEvent(db: DatabaseClient, event: OutboxEventInput): Promise<string> {
  const res = await db.query<{ id: string }>(
    `INSERT INTO public.outbox_events (aggregate_type, aggregate_id, event_type, payload)
     VALUES ($1, $2, $3, $4::jsonb)
     RETURNING id`,
    [event.aggregateType, event.aggregateId, event.eventType, JSON.stringify(event.payload)]
  );
  const row = res.rows[0];
  if (!row) {
    throw new Error('Failed to record outbox event');
  }
  return row.id;
}
