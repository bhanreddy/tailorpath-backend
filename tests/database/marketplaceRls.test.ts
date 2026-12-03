import { randomUUID } from 'node:crypto';
import { afterAll,beforeAll,describe,expect,it } from 'vitest';
import { createTestDatabase,type TestPostgresContext } from '../helpers/pgliteDb.js';

describe('Marketplace Data API and Storage RLS',() => {
  let ctx:TestPostgresContext;
  beforeAll(async() => { ctx=await createTestDatabase(); });
  afterAll(async() => { await ctx?.pg.close(); });

  it('denies direct private catalog reads, stock writes and private object access for client roles',async() => {
    await ctx.pg.query("INSERT INTO storage.objects(bucket_id,name) VALUES('catalog-private','pending/test')");
    for (const role of ['authenticated','anon'] as const) {
      await ctx.pg.exec(role==='anon' ? 'SET ROLE anon' : 'SET ROLE authenticated');
      try {
        await expect(ctx.pg.query('SELECT * FROM public.vendor_offers')).rejects.toThrow(/permission denied/);
        await expect(ctx.pg.query('SELECT * FROM public.product_revisions')).rejects.toThrow(/permission denied/);
        await expect(ctx.pg.query('SELECT public.market_quote($1,1)',[randomUUID()])).rejects.toThrow(/permission denied/);
        await expect(ctx.pg.query('UPDATE public.inventories SET available_qty=7')).rejects.toThrow(/permission denied/);
        expect((await ctx.pg.query("SELECT id FROM storage.objects WHERE bucket_id='catalog-private'")).rows).toHaveLength(0);
        await expect(ctx.pg.query("INSERT INTO storage.objects(bucket_id,name) VALUES('catalog-private','pending/write')")).rejects.toThrow(/row-level security/);
      } finally {
        await ctx.pg.exec('RESET ROLE');
      }
    }
  });
});
