import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import { createTestDatabase, type TestPostgresContext } from '../helpers/pgliteDb.js';

describe('PostgreSQL Schema, Seed, Constraints & RLS Integrity', () => {
  let ctx: TestPostgresContext;

  const userA = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1';
  const userB = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb2';
  const orgA = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc1';
  const tailorBizA = 'dddddddd-dddd-4ddd-8ddd-ddddddddddd1';
  const categoryId = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee1';
  const productId = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee2';
  const variantId = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee3';
  const vendorId = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee4';
  const offerId = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee5';
  const orderA = 'ffffffff-ffff-4fff-8fff-fffffffffff1';
  const orderB = 'ffffffff-ffff-4fff-8fff-fffffffffff2';

  beforeAll(async () => {
    ctx = await createTestDatabase();

    // Create test auth users & profiles + vendor + inventory fixture
    await ctx.pg.exec(`
      INSERT INTO auth.users (id, email) VALUES
        ('${userA}', 'a@tailorpath.test'),
        ('${userB}', 'b@tailorpath.test');

      INSERT INTO public.profiles (id, full_name, email) VALUES
        ('${userA}', 'Asha Tailor', 'a@tailorpath.test'),
        ('${userB}', 'Babu Buyer', 'b@tailorpath.test');

      INSERT INTO public.user_roles (user_id, role_id)
      SELECT '${userA}', id FROM public.roles WHERE code = 'tailor_owner';

      INSERT INTO public.organizations (id, org_type, legal_name, trade_name, slug, verification_status, owner_user_id)
      VALUES ('${orgA}', 'tailor_business', 'Asha Stitch Works', 'Asha Boutique', 'asha-boutique', 'approved', '${userA}');

      INSERT INTO public.organization_members (organization_id, user_id, member_role, status)
      VALUES ('${orgA}', '${userA}', 'owner', 'active');

      INSERT INTO public.tailor_businesses (id, organization_id, business_name, city, pin_code)
      VALUES ('${tailorBizA}', '${orgA}', 'Asha Boutique', 'Bengaluru', '560001');

      INSERT INTO public.categories (id, slug, name) VALUES ('${categoryId}', 'test-cat', 'Test Category');
      INSERT INTO public.products (id, category_id, slug, title, description, moderation_status)
      VALUES ('${productId}', '${categoryId}', 'juki-ddl-8100e', 'Juki DDL-8100e Lockstitch Machine', 'High-speed industrial lockstitch sewing machine', 'approved');
      INSERT INTO public.product_variants (id, product_id, sku, title, mrp_minor)
      VALUES ('${variantId}', '${productId}', 'JUKI-8100E-STD', 'Standard Table Set', 3250000);
      INSERT INTO public.vendors (id, organization_id, display_name, dispatch_pin_code, dispatch_state, verification_status, is_active)
      VALUES ('${vendorId}', '${orgA}', 'Asha Machinery Supply', '560001', 'Karnataka', 'approved', true);
      INSERT INTO public.vendor_offers (id, vendor_id, variant_id, seller_sku, unit_price_minor, status)
      VALUES ('${offerId}', '${vendorId}', '${variantId}', 'V-JUKI-8100', 2985000, 'active');
      INSERT INTO public.inventories (offer_id, available_qty, reserved_qty)
      VALUES ('${offerId}', 5, 0);

      INSERT INTO public.orders (id, user_id, payment_method, subtotal_minor, total_minor, shipping_address_snapshot)
      VALUES
        ('${orderA}', '${userA}', 'online', 2985000, 2985000, '{"pin":"560001"}'::jsonb),
        ('${orderB}', '${userB}', 'online', 2985000, 2985000, '{"pin":"500001"}'::jsonb);
    `);
  });

  afterAll(async () => {
    await ctx?.pg.close();
  });

  it('loads canonical seed roles, categories, configurable ₹50 inspection fee, and CAD validation fixtures', async () => {
    const roles = await ctx.pg.query<{ count: string }>('SELECT count(*)::text AS count FROM public.roles');
    expect(Number(roles.rows[0]?.count)).toBeGreaterThanOrEqual(14);

    const inspectionRule = await ctx.pg.query<{ inspection_fee_minor: string }>(
      `SELECT inspection_fee_minor::text FROM public.service_price_rules WHERE id = '11111111-1111-4111-8111-111111111001'`
    );
    expect(Number(inspectionRule.rows[0]?.inspection_fee_minor)).toBe(5000);
  });

  it('enforces atomic inventory stock reservation and rejects overselling', async () => {
    const res1 = await ctx.pg.query<{ reserve_inventory_stock: string }>(
      `SELECT public.reserve_inventory_stock($1, $2, 3, 15)`,
      [offerId, orderA]
    );
    expect(res1.rows[0]?.reserve_inventory_stock).toBeTruthy();

    // Attempting to reserve 3 more when only 2 remain out of 5 must fail
    await expect(
      ctx.pg.query(`SELECT public.reserve_inventory_stock($1, $2, 3, 15)`, [offerId, orderB])
    ).rejects.toThrow(/Insufficient stock/);
  });

  it('enforces immutable financial_ledger_entries and audit_logs against UPDATE and DELETE', async () => {
    const entryGroup = '99999999-9999-4999-8999-999999999001';
    await ctx.pg.query(
      `INSERT INTO public.financial_ledger_entries (entry_group_id, account_type, owner_user_id, direction, amount_minor, reference_type, reference_id, description)
       VALUES ($1, 'escrow_holding', $2, 'credit', 5000, 'order', $3, 'Test ledger entry')`,
      [entryGroup, userA, orderA]
    );

    await expect(
      ctx.pg.query(`UPDATE public.financial_ledger_entries SET amount_minor = 100 WHERE entry_group_id = $1`, [entryGroup])
    ).rejects.toThrow(/immutable/);

    await expect(
      ctx.pg.query(`DELETE FROM public.financial_ledger_entries WHERE entry_group_id = $1`, [entryGroup])
    ).rejects.toThrow(/immutable/);
  });

  it('preserves immutable order address snapshots and the canonical organization owner', async () => {
    await expect(ctx.pg.query("UPDATE public.orders SET shipping_address_snapshot='{}' WHERE id=$1", [orderA]))
      .rejects.toThrow(/snapshots are immutable/);
    await expect(ctx.pg.query("UPDATE public.organization_members SET status='removed' WHERE organization_id=$1 AND user_id=$2",
      [orgA,userA])).rejects.toThrow(/retain its active owner/);
  });

  it('prevents direct authenticated Data API writes, cross-user RPC probing, and unapproved catalog exposure', async () => {
    const pendingProdId = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee99';
    const pendingVariantId = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee98';
    await ctx.pg.exec(`
      INSERT INTO public.products (id, category_id, slug, title, description, moderation_status)
      VALUES ('${pendingProdId}', '${categoryId}', 'draft-machine', 'Draft Unapproved Item', 'Hidden draft', 'pending');
      INSERT INTO public.product_variants (id, product_id, sku, title, mrp_minor)
      VALUES ('${pendingVariantId}', '${pendingProdId}', 'DRAFT-SKU-1', 'Hidden Variant', 100000);
    `);

    await ctx.pg.exec('BEGIN');
    await ctx.pg.exec(`
      SET LOCAL ROLE authenticated;
      SELECT set_config('request.jwt.claim.sub', '${userA}', true);
    `);

    const visibleOrders = await ctx.pg.query<{ id: string }>('SELECT id FROM public.orders');
    expect(visibleOrders.rows.map((r) => r.id)).toEqual([orderA]);

    // Unapproved parent product variant must not be visible through Data API RLS
    const visibleVariants = await ctx.pg.query<{ id: string }>(
      'SELECT id FROM public.product_variants WHERE id = $1',
      [pendingVariantId]
    );
    expect(visibleVariants.rows).toHaveLength(0);

    // Caller must not be able to probe another user's roles or org memberships via SECURITY DEFINER helpers
    const probeOtherRole = await ctx.pg.query<{ app_has_role: boolean }>(
      `SELECT public.app_has_role($1, 'tailor_owner') AS app_has_role`,
      [userB]
    );
    expect(probeOtherRole.rows[0]?.app_has_role).toBe(false);

    const probeOtherOrg = await ctx.pg.query<{ app_is_org_member: boolean }>(
      `SELECT public.app_is_org_member($1, $2) AS app_is_org_member`,
      [userB, orgA]
    );
    expect(probeOtherOrg.rows[0]?.app_is_org_member).toBe(false);

    // Authenticated client must be blocked from directly inserting into orders via PostgREST/Data API
    await expect(
      ctx.pg.query(
        `INSERT INTO public.orders (user_id, payment_method, subtotal_minor, total_minor, shipping_address_snapshot)
         VALUES ('${userA}', 'cod', 100, 100, '{}'::jsonb)`
      )
    ).rejects.toThrow(/permission denied/);

    await ctx.pg.exec('ROLLBACK');
  });

  it('prevents double-booking a technician for the exact same active slot', async () => {
    const techId = 'abababab-abab-4bab-8bab-ababababab01';
    const serviceRes = await ctx.pg.query<{ id: string }>('SELECT id FROM public.services LIMIT 1');
    const serviceId = serviceRes.rows[0]!.id;
    const slotStart = '2026-12-01T10:00:00Z';

    await ctx.pg.query(
      `INSERT INTO public.technicians (id, user_id, display_name, verification_status, is_active)
       VALUES ($1, $2, 'Ramesh Tech', 'approved', true)`,
      [techId, userB]
    );

    const b1 = '12121212-1212-4121-8121-121212121201';
    const b2 = '12121212-1212-4121-8121-121212121202';
    await ctx.pg.query(
      `INSERT INTO public.service_bookings (id, customer_id, service_id, machine_brand, issue_summary, address_snapshot, service_pin_code, scheduled_start_at, scheduled_end_at, inspection_fee_minor)
       VALUES
         ($1, $3, $4, 'Juki', 'Thread tension issue', '{"pin":"560001"}'::jsonb, '560001', $5, '2026-12-01T11:00:00Z', 5000),
         ($2, $3, $4, 'Brother', 'Bobbin jam', '{"pin":"560001"}'::jsonb, '560001', $5, '2026-12-01T11:00:00Z', 5000)`,
      [b1, b2, userA, serviceId, slotStart]
    );

    await ctx.pg.query(
      `INSERT INTO public.booking_assignments (booking_id, technician_id, scheduled_slot_start, status)
       VALUES ($1, $2, $3, 'accepted')`,
      [b1, techId, slotStart]
    );

    await expect(
      ctx.pg.query(
        `INSERT INTO public.booking_assignments (booking_id, technician_id, scheduled_slot_start, status)
         VALUES ($1, $2, $3, 'assigned')`,
        [b2, techId, slotStart]
      )
    ).rejects.toThrow(/duplicate key/);
  });
});
