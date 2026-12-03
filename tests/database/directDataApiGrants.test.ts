import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { createTestDatabase, type TestPostgresContext } from '../helpers/pgliteDb.js';

describe('Direct Data API least privilege', () => {
  let ctx: TestPostgresContext;

  beforeAll(async () => {
    ctx = await createTestDatabase(async (name, db) => {
      if (name !== '0067_direct_data_api_boundaries.sql') return;
      // Model legacy Supabase owner defaults and inherited grants on an upgraded project.
      await db.exec(`
        ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated;
        ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO anon, authenticated;
        ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO anon, authenticated;
        GRANT SELECT ON public.market_offer_stock TO anon, authenticated;
        GRANT UPDATE ON public.orders TO authenticated;
        GRANT EXECUTE ON FUNCTION public.admin_session_state(uuid,uuid) TO authenticated;
        GRANT USAGE ON SEQUENCE public.business_ref_seq TO anon;
      `);
    });
  });
  afterAll(async () => { await ctx?.pg.close(); });

  it('keeps application views, writes, private RPCs and sequences off the client grant surface', async () => {
    const { rows } = await ctx.db.query(`SELECT
      has_table_privilege('anon','public.market_offer_stock','select') AS stock_view,
      has_table_privilege('authenticated','public.orders','update') AS order_write,
      has_function_privilege('authenticated','public.admin_session_state(uuid,uuid)','execute') AS admin_rpc,
      has_sequence_privilege('anon','public.business_ref_seq','usage') AS sequence_usage,
      has_schema_privilege('authenticated','public','create') AS schema_write`);
    expect(rows).toEqual([{ stock_view:false, order_write:false, admin_rpc:false, sequence_usage:false, schema_write:false }]);
  });

  it('preserves existing narrow read and RLS helper grants', async () => {
    const { rows } = await ctx.db.query(`SELECT
      has_column_privilege('anon','public.products','title','select') AS public_product,
      has_table_privilege('anon','public.products','select') AS full_product,
      has_table_privilege('authenticated','public.orders','select') AS customer_order,
      has_function_privilege('authenticated','public.app_current_user_id()','execute') AS rls_helper,
      has_function_privilege('anon','public.app_current_user_id()','execute') AS anon_rls_helper`);
    expect(rows).toEqual([{ public_product:true, full_product:false, customer_order:true, rls_helper:true, anon_rls_helper:false }]);
  });

  it('requires an explicit client grant on new application objects', async () => {
    await ctx.pg.exec(`CREATE TABLE public.phase13_new_relation (id int);
      CREATE SEQUENCE public.phase13_new_sequence;
      CREATE FUNCTION public.phase13_new_routine() RETURNS int LANGUAGE sql AS 'SELECT 1';`);
    const { rows } = await ctx.db.query(`SELECT
      has_table_privilege('authenticated','public.phase13_new_relation','select') AS relation_read,
      has_sequence_privilege('anon','public.phase13_new_sequence','usage') AS sequence_usage,
      has_function_privilege('authenticated','public.phase13_new_routine()','execute') AS routine_execute`);
    expect(rows).toEqual([{ relation_read:false, sequence_usage:false, routine_execute:false }]);
  });
});
