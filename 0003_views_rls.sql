-- =====================================================================
-- 0003_views_rls.sql  -  View, Calendar, RLS, grant, Realtime
-- =====================================================================

-- ---------- View (security_invoker: RLS tabel dasar tetap berlaku) ----------
create or replace view public.v_stock with (security_invoker = true) as
select p.id as product_id, p.sku, p.item_name, p.variation, i.qty, p.uom,
       p.cogs_per_unit, (i.qty * p.cogs_per_unit) as total_value, p.active
  from public.products p join public.inventory i on i.product_id = p.id;

-- Summary Olah Data = order terkirim yang belum dibayar & belum diretur
create or replace view public.v_summary_olah_data with (security_invoker = true) as
select o.order_date, s.ship_date, o.order_id, s.resi_no, s.courier,
       oi.sku, oi.variation, oi.qty, oi.uom,
       oi.cogs_total as cogs,
       null::numeric as pendapatan,
       null::numeric as profit,
       oi.id as order_item_id
  from public.orders o
  join public.shipments s on s.order_ref = o.id
  join public.order_items oi on oi.order_ref = o.id
 where o.order_status = 'SHIPPED' and o.payment_status = 'UNPAID';

create or replace view public.v_finance with (security_invoker = true) as
select f.id, f.order_date, f.ship_date, f.order_id, f.sku, f.variation, f.qty, f.uom,
       f.cogs, f.received as dana_diterima, f.profit, f.profit_pct as persen_profit,
       f.notes, f.txn_type, f.txn_date
  from public.finance_transactions f;

create or replace view public.v_problem_orders_active with (security_invoker = true) as
select * from public.problem_orders where active;

create or replace view public.v_finance_summary with (security_invoker = true) as
select coalesce(sum(received), 0)                                       as total_dana_diterima,
       coalesce(sum(cogs), 0)                                           as total_cogs,
       coalesce(sum(profit), 0)                                         as total_profit,
       case when coalesce(sum(cogs), 0) = 0 then null
            else round(sum(profit) / sum(cogs) * 100, 6) end            as persen_profit_keseluruhan,
       count(distinct order_id) filter (where txn_type = 'PENJUALAN')   as total_order_berhasil,
       coalesce(sum(received) filter (where txn_type = 'PENGGANTIAN_DANA'), 0) as total_penggantian_dana
  from public.finance_transactions;

create or replace view public.v_dashboard with (security_invoker = true) as
select (select count(*) from public.orders)                                       as total_order,
       (select count(*) from public.shipments)                                    as total_pesanan_dikirim,
       (select count(*) from public.problem_orders where active)                  as total_pesanan_bermasalah,
       (select coalesce(sum(qty), 0) from public.inventory)                       as total_stock,
       (select coalesce(sum(received), 0) from public.finance_transactions)       as total_pendapatan,
       (select coalesce(sum(cogs), 0) from public.finance_transactions)           as total_cogs,
       (select coalesce(sum(profit), 0) from public.finance_transactions)         as total_profit,
       (select count(*) from public.finance_transactions)                         as total_transaksi;

-- ---------- Calendar: rangkuman harian, zona waktu Asia/Jakarta ----------
-- Tanggal mengikuti jenis aktivitas:
--  order masuk=order_date, dikirim=ship_date, dibatalkan=tanggal proses,
--  barang dikembalikan=tanggal konfirmasi stok kembali, pembayaran=paid_at,
--  inventory=tanggal perubahan stok.
create or replace function public.calendar_month(p_year int, p_month int)
returns table (
  day date, order_masuk bigint, pesanan_dikirim bigint, pesanan_dibatalkan bigint,
  barang_dikembalikan bigint, pembayaran_berhasil bigint, total_dana_diterima numeric,
  total_cogs numeric, total_profit numeric, penjualan_offline_qty bigint,
  penambahan_stock_qty bigint, penggantian_dana numeric)
language plpgsql stable security invoker set search_path = public, pg_temp as $$
declare v_from date := make_date(p_year, p_month, 1); v_to date;
begin
  v_to := (v_from + interval '1 month')::date;
  return query
  with d as (select g::date as day from generate_series(v_from, v_to - 1, interval '1 day') g),
  a_order as (select (order_date at time zone 'Asia/Jakarta')::date as day, count(*) n from orders
               where order_date >= v_from::timestamp at time zone 'Asia/Jakarta'
                 and order_date <  v_to::timestamp   at time zone 'Asia/Jakarta' group by 1),
  a_ship as (select (ship_date at time zone 'Asia/Jakarta')::date as day, count(*) n from shipments
               where ship_date >= v_from::timestamp at time zone 'Asia/Jakarta'
                 and ship_date <  v_to::timestamp   at time zone 'Asia/Jakarta' group by 1),
  a_cancel as (select (created_at at time zone 'Asia/Jakarta')::date as day, count(*) n from problem_orders
               where problem_type = 'CANCELLED_BEFORE_SHIPMENT'
                 and created_at >= v_from::timestamp at time zone 'Asia/Jakarta'
                 and created_at <  v_to::timestamp   at time zone 'Asia/Jakarta' group by 1),
  a_ret as (select (txn_date at time zone 'Asia/Jakarta')::date as day, count(*) n from inventory_transactions
               where txn_type = 'RETURN_IN'
                 and txn_date >= v_from::timestamp at time zone 'Asia/Jakarta'
                 and txn_date <  v_to::timestamp   at time zone 'Asia/Jakarta' group by 1),
  a_pay as (select (paid_at at time zone 'Asia/Jakarta')::date as day, count(*) n from payment_transactions
               where paid_at >= v_from::timestamp at time zone 'Asia/Jakarta'
                 and paid_at <  v_to::timestamp   at time zone 'Asia/Jakarta' group by 1),
  a_fin as (select (txn_date at time zone 'Asia/Jakarta')::date as day,
                   sum(received) filter (where txn_type = 'PENJUALAN') as dana,
                   sum(cogs)     filter (where txn_type = 'PENJUALAN') as cogs,
                   sum(profit)   filter (where txn_type = 'PENJUALAN') as profit,
                   sum(received) filter (where txn_type = 'PENGGANTIAN_DANA') as ganti
              from finance_transactions
             where txn_date >= v_from::timestamp at time zone 'Asia/Jakarta'
               and txn_date <  v_to::timestamp   at time zone 'Asia/Jakarta' group by 1),
  a_off as (select (txn_date at time zone 'Asia/Jakarta')::date as day, sum(-qty_change) n from inventory_transactions
               where txn_type = 'OFFLINE_SALE'
                 and txn_date >= v_from::timestamp at time zone 'Asia/Jakarta'
                 and txn_date <  v_to::timestamp   at time zone 'Asia/Jakarta' group by 1),
  a_in as (select (txn_date at time zone 'Asia/Jakarta')::date as day, sum(qty_change) n from inventory_transactions
               where txn_type = 'STOCK_IN'
                 and txn_date >= v_from::timestamp at time zone 'Asia/Jakarta'
                 and txn_date <  v_to::timestamp   at time zone 'Asia/Jakarta' group by 1)
  select d.day,
         coalesce(a_order.n, 0), coalesce(a_ship.n, 0), coalesce(a_cancel.n, 0), coalesce(a_ret.n, 0),
         coalesce(a_pay.n, 0), coalesce(a_fin.dana, 0), coalesce(a_fin.cogs, 0), coalesce(a_fin.profit, 0),
         coalesce(a_off.n, 0)::bigint, coalesce(a_in.n, 0)::bigint, coalesce(a_fin.ganti, 0)
    from d
    left join a_order  using (day) left join a_ship using (day) left join a_cancel using (day)
    left join a_ret    using (day) left join a_pay  using (day) left join a_fin    using (day)
    left join a_off    using (day) left join a_in   using (day)
   order by d.day;
end $$;

-- ---------- Row Level Security ----------
do $$
declare t text;
begin
  foreach t in array array['profiles','products','inventory','upload_history','upload_rows',
    'match_runs','match_results','review_items','processing_logs','audit_logs','orders','shipments',
    'order_items','inventory_transactions','payment_transactions','payment_allocations','returns',
    'problem_orders','finance_transactions'] loop
    execute format('alter table public.%I enable row level security', t);
    if t <> 'profiles' then
      execute format('create policy %I on public.%I for select to authenticated using (private.is_staff())',
                     'staff_read_' || t, t);
    end if;
  end loop;
end $$;

-- profil: pengguna lihat dirinya sendiri, owner melihat/mengubah semua
create policy profiles_read on public.profiles for select to authenticated
  using (id = auth.uid() or private.is_owner());
create policy profiles_owner_update on public.profiles for update to authenticated
  using (private.is_owner()) with check (private.is_owner());

-- Tidak ada policy INSERT/UPDATE/DELETE pada tabel transaksi: semua perubahan
-- hanya lewat fungsi RPC (security definer) di atas.

-- ---------- Grant ----------
revoke all on all tables    in schema public from anon, authenticated;
revoke all on all functions in schema public from public, anon, authenticated;
revoke all on all functions in schema private from public, anon, authenticated;
revoke all on schema private from public, anon, authenticated;

-- Policy RLS dievaluasi dengan hak pemanggil, jadi dua fungsi pemeriksa peran
-- (hanya mengembalikan true/false untuk pemanggil sendiri) harus bisa dieksekusi.
-- Schema private TIDAK diekspos ke API (hanya schema public yang diekspos Supabase).
grant usage on schema private to authenticated;
grant execute on function private.is_staff(), private.is_owner() to authenticated;

grant usage on schema public to authenticated;
grant select on all tables in schema public to authenticated;
grant update (full_name, role, active) on public.profiles to authenticated;   -- dibatasi RLS: hanya owner

grant execute on function
  public.stage_upload(text, text, text, jsonb, jsonb),
  public.match_orders(bigint, bigint),
  public.process_shipped(bigint),
  public.process_cancelled(bigint),
  public.process_payment(bigint),
  public.process_returns(bigint),
  public.resolve_returned(bigint),
  public.resolve_compensation(bigint, numeric),
  public.resolve_dismiss(bigint),
  public.upsert_product(text, text, text, text, numeric),
  public.add_stock(text, integer, text, text),
  public.offline_sale(text, integer, text, text),
  public.calendar_month(int, int)
to authenticated;

-- ---------- Realtime ----------
do $$
declare t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['products','inventory','inventory_transactions','orders','order_items',
      'shipments','problem_orders','finance_transactions','payment_transactions','review_items','upload_history'] loop
      execute format('alter publication supabase_realtime add table public.%I', t);
    end loop;
  end if;
end $$;
