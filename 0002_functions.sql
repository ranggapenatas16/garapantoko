-- =====================================================================
-- 0002_functions.sql  -  Logika bisnis atomik (dipanggil frontend via RPC)
-- Setiap fungsi berjalan dalam SATU transaksi database: berhasil semua
-- atau batal semua. Semua fungsi memeriksa private.require_staff().
-- =====================================================================

-- ---------- helper ----------
create or replace function private.try_numeric(t text) returns numeric
language plpgsql immutable as $$
begin return t::numeric; exception when others then return null; end $$;

-- Tanggal tanpa zona waktu dianggap Asia/Jakarta.
create or replace function private.try_ts(t text) returns timestamptz
language plpgsql stable as $$
begin
  if t is null or btrim(t) = '' then return null; end if;
  if t ~ '[T ][0-9]{2}:[0-9]{2}.*(Z|[+-][0-9]{2}(:?[0-9]{2})?)$' then
    return t::timestamptz;
  end if;
  return (t::timestamp) at time zone 'Asia/Jakarta';
exception when others then return null;
end $$;

create or replace function private.add_review(p_kind text, p_order text, p_detail text, p_batch bigint)
returns void language sql security definer set search_path = public, pg_temp as $$
  insert into public.review_items (kind, order_id, detail, batch_id)
  values (p_kind, p_order, p_detail, p_batch)
  on conflict (kind, order_id, batch_id)
  do update set detail = excluded.detail, status = 'OPEN';
$$;

create or replace function private.refresh_return_status(p_order_ref bigint) returns void
language sql security definer set search_path = public, pg_temp as $$
  update public.returns r
     set return_status = case when exists (select 1 from public.problem_orders po
                                           where po.order_ref = p_order_ref and po.active)
                              then 'REPORTED' else 'RESOLVED' end
   where r.order_ref = p_order_ref;
$$;

create or replace function private.log_processing(p_action text, p_batch bigint, p_summary jsonb)
returns void language sql security definer set search_path = public, pg_temp as $$
  insert into public.processing_logs (action, batch_id, summary, created_by)
  values (p_action, p_batch, p_summary, auth.uid());
$$;

-- =====================================================================
-- 1. STAGING UPLOAD  (frontend mem-parse Excel/CSV lalu kirim baris
--    yang sudah di-mapping; semua nilai dikirim sebagai STRING agar
--    angka nol di depan pada Order ID / Resi tidak hilang)
--
--  Kunci JSON per jenis:
--   RESI    : order_id, resi_no
--   SHIPPED : order_date, ship_date, order_id, resi_no, courier, sku, variation, qty, uom
--   PAYMENT : order_id, amount, paid_at(opsional)
--   RETURN  : order_id, info(opsional)
-- =====================================================================
create or replace function public.stage_upload(
  p_kind text, p_file_name text, p_file_hash text, p_rows jsonb, p_mapping jsonb default '{}'
) returns bigint
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_id bigint;
begin
  if p_kind not in ('RESI','SHIPPED','PAYMENT','RETURN') then
    raise exception 'Jenis upload tidak valid: %', p_kind;
  end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) = 0 then
    raise exception 'File kosong atau tidak terbaca';
  end if;
  if exists (select 1 from upload_history
             where kind = p_kind and file_hash = p_file_hash and status = 'PROCESSED') then
    raise exception 'File ini sudah pernah diproses sebelumnya (%)', p_file_name;
  end if;

  insert into upload_history (kind, file_name, file_hash, mapping, created_by)
  values (p_kind, p_file_name, p_file_hash, coalesce(p_mapping, '{}'), v_uid)
  returning id into v_id;

  insert into upload_rows (batch_id, row_no, data, error)
  select v_id, e.ord::int,
         jsonb_strip_nulls(jsonb_build_object(
           'order_id',   f.oid,
           'resi_no',    f.resi,
           'sku',        f.sku,
           'variation',  f.var,
           'uom',        f.uom,
           'courier',    f.courier,
           'info',       f.info,
           'qty',        case when f.qty_n is not null and f.qty_n = floor(f.qty_n) and f.qty_n > 0
                              then f.qty_n::bigint::text end,
           'amount',     case when f.amt_n is not null and f.amt_n >= 0 and f.amt_n = round(f.amt_n)
                              then f.amt_n::numeric(18,0)::text end,
           'order_date', private.try_ts(f.odate)::text,
           'ship_date',  private.try_ts(f.sdate)::text,
           'paid_at',    private.try_ts(f.pdate)::text)),
         case p_kind
           when 'RESI' then
             case when f.oid is null then 'Order ID kosong'
                  when f.resi is null then 'Nomor resi kosong' end
           when 'SHIPPED' then
             case when f.oid is null then 'Order ID kosong'
                  when f.resi is null then 'Nomor resi kosong'
                  when f.sku is null then 'SKU kosong'
                  when f.qty_n is null or f.qty_n <= 0 or f.qty_n <> floor(f.qty_n) then 'QTY tidak valid'
                  when f.odate is not null and private.try_ts(f.odate) is null then 'Tanggal pesanan tidak valid'
                  when f.sdate is not null and private.try_ts(f.sdate) is null then 'Tanggal pengiriman tidak valid' end
           when 'PAYMENT' then
             case when f.oid is null then 'Order ID kosong'
                  when f.amt_n is null or f.amt_n < 0 then 'Pendapatan tidak valid'
                  when f.amt_n <> round(f.amt_n) then 'Pendapatan harus rupiah bulat'
                  when f.pdate is not null and private.try_ts(f.pdate) is null then 'Tanggal pembayaran tidak valid' end
           when 'RETURN' then
             case when f.oid is null then 'Order ID kosong' end
         end
  from jsonb_array_elements(p_rows) with ordinality as e(r, ord)
  cross join lateral (
    select nullif(btrim(e.r->>'order_id'), '')   as oid,
           nullif(btrim(e.r->>'resi_no'), '')    as resi,
           nullif(btrim(e.r->>'sku'), '')        as sku,
           nullif(btrim(e.r->>'variation'), '')  as var,
           nullif(btrim(e.r->>'uom'), '')        as uom,
           nullif(btrim(e.r->>'courier'), '')    as courier,
           nullif(btrim(e.r->>'info'), '')       as info,
           nullif(btrim(e.r->>'order_date'), '') as odate,
           nullif(btrim(e.r->>'ship_date'), '')  as sdate,
           nullif(btrim(e.r->>'paid_at'), '')    as pdate,
           private.try_numeric(nullif(btrim(e.r->>'qty'), ''))    as qty_n,
           private.try_numeric(nullif(btrim(e.r->>'amount'), '')) as amt_n
  ) f;

  update upload_history h
     set total_rows = x.t, error_rows = x.e, valid_rows = x.t - x.e
    from (select count(*) t, count(*) filter (where error is not null) e
            from upload_rows where batch_id = v_id) x
   where h.id = v_id;

  perform private.log_processing('STAGE_' || p_kind, v_id,
          (select to_jsonb(h) - 'mapping' from upload_history h where h.id = v_id));
  return v_id;
end $$;

-- =====================================================================
-- 2. PENCOCOKAN RESI vs PESANAN DIKIRIM  (tombol OLAH DATA)
-- =====================================================================
create or replace function public.match_orders(p_resi_batch bigint, p_shipped_batch bigint)
returns bigint
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_run bigint;
  v_summary jsonb;
begin
  if (select kind from upload_history where id = p_resi_batch) is distinct from 'RESI' then
    raise exception 'Batch resi tidak valid'; end if;
  if (select kind from upload_history where id = p_shipped_batch) is distinct from 'SHIPPED' then
    raise exception 'Batch pesanan dikirim tidak valid'; end if;

  insert into match_runs (resi_batch_id, shipped_batch_id, created_by)
  values (p_resi_batch, p_shipped_batch, v_uid) returning id into v_run;

  with resi as (
    select data->>'order_id' as order_id, min(data->>'resi_no') as resi_no,
           count(distinct upper(data->>'resi_no')) as n_resi
      from upload_rows where batch_id = p_resi_batch and error is null group by 1
  ), ship as (
    select data->>'order_id' as order_id, min(data->>'resi_no') as resi_no,
           count(distinct upper(data->>'resi_no')) as n_resi
      from upload_rows where batch_id = p_shipped_batch and error is null group by 1
  )
  insert into match_results (run_id, order_id, resi_no, shipped_resi_no, category)
  select v_run, r.order_id, r.resi_no, s.resi_no,
         case when r.n_resi > 1 or coalesce(s.n_resi, 0) > 1 then 'RESI_CONFLICT'
              when s.order_id is null                          then 'CANCELLED'
              when upper(r.resi_no) = upper(s.resi_no)         then 'MATCHED'
              else 'RESI_MISMATCH' end
    from resi r left join ship s on s.order_id = r.order_id
  union all
  select v_run, s.order_id, null, s.resi_no, 'SHIPPED_NOT_IN_RESI'
    from ship s left join resi r on r.order_id = s.order_id
   where r.order_id is null;

  insert into review_items (kind, order_id, detail, batch_id)
  select m.category, m.order_id,
         case m.category
           when 'RESI_MISMATCH' then 'Resi file resi: ' || coalesce(m.resi_no,'-') || ' | resi file pengiriman: ' || coalesce(m.shipped_resi_no,'-')
           when 'RESI_CONFLICT' then 'Satu Order ID memiliki lebih dari satu nomor resi'
           else 'Order ID ada di file pengiriman tetapi tidak ada di file resi' end,
         p_shipped_batch
    from match_results m
   where m.run_id = v_run and m.category in ('RESI_MISMATCH','RESI_CONFLICT','SHIPPED_NOT_IN_RESI')
  on conflict (kind, order_id, batch_id) do nothing;

  select jsonb_build_object(
    'matched',             count(*) filter (where category = 'MATCHED'),
    'cancelled',           count(*) filter (where category = 'CANCELLED'),
    'resi_mismatch',       count(*) filter (where category = 'RESI_MISMATCH'),
    'resi_conflict',       count(*) filter (where category = 'RESI_CONFLICT'),
    'shipped_not_in_resi', count(*) filter (where category = 'SHIPPED_NOT_IN_RESI'),
    'dup_resi_rows', (select count(*) - count(distinct data->>'order_id')
                        from upload_rows where batch_id = p_resi_batch and error is null),
    'dup_shipped_rows', (select count(*) - count(distinct (upper(data->>'order_id') || '|' || upper(data->>'sku') || '|' || coalesce(data->>'variation','')))
                        from upload_rows where batch_id = p_shipped_batch and error is null),
    'error_rows_resi',     (select error_rows from upload_history where id = p_resi_batch),
    'error_rows_shipped',  (select error_rows from upload_history where id = p_shipped_batch)
  ) into v_summary from match_results where run_id = v_run;

  update match_runs set summary = v_summary where id = v_run;
  perform private.log_processing('MATCH', v_run, v_summary);
  return v_run;
end $$;

-- Baris pengiriman per order (duplikat key SKU+variasi dibuang, ambil baris pertama)
create or replace function private.shipped_lines(p_batch bigint, p_order text)
returns table (sku text, variation text, qty int, uom text, order_date timestamptz,
               ship_date timestamptz, courier text, resi_no text,
               product_id bigint, cogs_per_unit numeric)
language sql stable security definer set search_path = public, pg_temp as $$
  select d.sku, d.variation, d.qty, d.uom, d.order_date, d.ship_date, d.courier, d.resi_no,
         p.id, p.cogs_per_unit
    from (
      select distinct on (upper(data->>'sku'), coalesce(data->>'variation', ''))
             data->>'sku' as sku, data->>'variation' as variation,
             (data->>'qty')::int as qty, data->>'uom' as uom,
             private.try_ts(data->>'order_date') as order_date,
             private.try_ts(data->>'ship_date') as ship_date,
             data->>'courier' as courier, data->>'resi_no' as resi_no
        from upload_rows
       where batch_id = p_batch and error is null and data->>'order_id' = p_order
       order by upper(data->>'sku'), coalesce(data->>'variation', ''), row_no
    ) d
    left join products p on upper(p.sku) = upper(d.sku)
$$;

-- =====================================================================
-- 3. PROSES FILE PESANAN DIKIRIM
--    - snapshot COGS per unit, stok online berkurang, masuk Summary Olah Data
--    - idempotent: order yang sudah ada dilewati
-- =====================================================================
create or replace function public.process_shipped(p_run_id bigint) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_run match_runs%rowtype;
  v_m record; v_l record;
  v_created int := 0; v_existing int := 0; v_review int := 0;
  v_oref bigint; v_item bigint; v_after int; v_missing int; v_short boolean; v_skus text;
  v_summary jsonb;
begin
  select * into v_run from match_runs where id = p_run_id;
  if not found then raise exception 'Run pencocokan tidak ditemukan'; end if;

  for v_m in select id, order_id from match_results
              where run_id = p_run_id and category = 'MATCHED' and not processed order by id loop

    if exists (select 1 from orders where order_id = v_m.order_id) then
      update match_results set processed = true where id = v_m.id;
      v_existing := v_existing + 1;
      continue;
    end if;

    select count(*) filter (where l.product_id is null),
           string_agg(l.sku, ', ') filter (where l.product_id is null)
      into v_missing, v_skus
      from private.shipped_lines(v_run.shipped_batch_id, v_m.order_id) l;
    if v_missing > 0 then
      perform private.add_review('SKU_NOT_FOUND', v_m.order_id,
              'SKU belum ada di master Stock: ' || v_skus, v_run.shipped_batch_id);
      v_review := v_review + 1;
      continue;
    end if;

    -- kunci baris stok (urut product_id agar tidak deadlock)
    perform 1 from inventory i
     where i.product_id in (select l.product_id from private.shipped_lines(v_run.shipped_batch_id, v_m.order_id) l)
     order by i.product_id for update;

    select exists (
      select 1 from (select l.product_id, sum(l.qty) as q
                       from private.shipped_lines(v_run.shipped_batch_id, v_m.order_id) l group by 1) n
        join inventory i on i.product_id = n.product_id
       where i.qty < n.q) into v_short;
    if v_short then
      perform private.add_review('INSUFFICIENT_STOCK', v_m.order_id,
              'Stok tidak cukup untuk order ini; tambah stok lalu proses ulang', v_run.shipped_batch_id);
      v_review := v_review + 1;
      continue;
    end if;

    insert into orders (order_id, order_date, source_batch_id)
    select v_m.order_id, min(l.order_date), v_run.shipped_batch_id
      from private.shipped_lines(v_run.shipped_batch_id, v_m.order_id) l
    returning id into v_oref;

    insert into shipments (order_ref, resi_no, courier, ship_date)
    select v_oref, min(l.resi_no), min(l.courier), min(l.ship_date)
      from private.shipped_lines(v_run.shipped_batch_id, v_m.order_id) l;

    for v_l in select * from private.shipped_lines(v_run.shipped_batch_id, v_m.order_id) loop
      insert into order_items (order_ref, product_id, sku, variation, qty, uom, cogs_per_unit_snapshot)
      values (v_oref, v_l.product_id, v_l.sku, v_l.variation, v_l.qty,
              coalesce(v_l.uom, (select uom from products where id = v_l.product_id)),
              v_l.cogs_per_unit)
      returning id into v_item;

      update inventory set qty = qty - v_l.qty where product_id = v_l.product_id returning qty into v_after;

      insert into inventory_transactions
        (product_id, txn_type, qty_change, qty_before, qty_after, uom, note, ref_order_item_id, created_by)
      values (v_l.product_id, 'ONLINE_SALE', -v_l.qty, v_after + v_l.qty, v_after,
              coalesce(v_l.uom, (select uom from products where id = v_l.product_id)),
              'Order ' || v_m.order_id, v_item, v_uid);
    end loop;

    update match_results set processed = true where id = v_m.id;
    update review_items set status = 'RESOLVED'
     where order_id = v_m.order_id and kind in ('SKU_NOT_FOUND','INSUFFICIENT_STOCK') and status = 'OPEN';
    v_created := v_created + 1;
  end loop;

  update upload_history
     set status = case when exists (select 1 from match_results
                                     where run_id = p_run_id and category = 'MATCHED' and not processed)
                       then 'PARTIAL' else 'PROCESSED' end
   where id = v_run.shipped_batch_id;

  v_summary := jsonb_build_object('created', v_created, 'already_exists', v_existing, 'sent_to_review', v_review);
  perform private.log_processing('PROCESS_SHIPPED', p_run_id, v_summary);
  return v_summary;
end $$;

-- =====================================================================
-- 4. PROSES FILE PESANAN DIBATALKAN  (stok TIDAK berubah)
-- =====================================================================
create or replace function public.process_cancelled(p_run_id bigint) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_run match_runs%rowtype;
  v_m record; v_created int := 0; v_existing int := 0; v_review int := 0; v_n int;
  v_summary jsonb;
begin
  select * into v_run from match_runs where id = p_run_id;
  if not found then raise exception 'Run pencocokan tidak ditemukan'; end if;

  for v_m in select id, order_id, resi_no from match_results
              where run_id = p_run_id and category = 'CANCELLED' and not processed order by id loop
    if exists (select 1 from orders where order_id = v_m.order_id) then
      perform private.add_review('CANCELLED_BUT_ALREADY_SHIPPED', v_m.order_id,
              'Order ini sudah tercatat terkirim pada proses sebelumnya', v_run.resi_batch_id);
      v_review := v_review + 1;
      continue;
    end if;
    insert into problem_orders (order_id, resi_no, problem_type, status_label, batch_id)
    values (v_m.order_id, v_m.resi_no, 'CANCELLED_BEFORE_SHIPMENT', 'Dibatalkan Sebelum Dikirim', v_run.resi_batch_id)
    on conflict do nothing;
    get diagnostics v_n = row_count;
    if v_n = 1 then v_created := v_created + 1; else v_existing := v_existing + 1; end if;
    update match_results set processed = true where id = v_m.id;
  end loop;

  update upload_history
     set status = case when exists (select 1 from match_results
                                     where run_id = p_run_id and category = 'CANCELLED' and not processed)
                       then 'PARTIAL' else 'PROCESSED' end
   where id = v_run.resi_batch_id;

  v_summary := jsonb_build_object('created', v_created, 'already_exists', v_existing, 'sent_to_review', v_review);
  perform private.log_processing('PROCESS_CANCELLED', p_run_id, v_summary);
  return v_summary;
end $$;

-- =====================================================================
-- 5. PROSES PEMBAYARAN + PEMBAGIAN PENDAPATAN MULTI-SKU
--    Bobot = COGS SKU / total COGS order. Selisih pembulatan dialokasikan
--    dengan metode largest remainder (residual) dalam satuan 1 rupiah:
--    SUM(pendapatan SKU) == pendapatan total, selalu tepat.
-- =====================================================================
create or replace function public.process_payment(p_batch bigint) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_r record; v_o orders%rowtype;
  v_total_cogs numeric; v_pay bigint; v_paid_at timestamptz;
  v_paid int := 0; v_review int := 0; v_sum numeric;
  v_summary jsonb;
begin
  if (select kind from upload_history where id = p_batch) is distinct from 'PAYMENT' then
    raise exception 'Batch pembayaran tidak valid'; end if;

  for v_r in
    select data->>'order_id' as order_id,
           count(distinct data->>'amount') as n_amount,
           (min(data->>'amount'))::numeric as amt,
           min(private.try_ts(data->>'paid_at')) as paid_at
      from upload_rows where batch_id = p_batch and error is null
     group by data->>'order_id' order by min(row_no)
  loop
    if v_r.n_amount > 1 then
      perform private.add_review('PAYMENT_CONFLICT', v_r.order_id,
              'Order ID muncul beberapa kali dengan nominal berbeda di file pembayaran', p_batch);
      v_review := v_review + 1; continue;
    end if;

    select * into v_o from orders where order_id = v_r.order_id for update;
    if not found then
      perform private.add_review('PAYMENT_UNMATCHED', v_r.order_id, 'Order ID tidak ditemukan di Olah Data', p_batch);
      v_review := v_review + 1; continue;
    end if;
    if v_o.payment_status = 'PAID' then
      perform private.add_review('PAYMENT_DUPLICATE', v_r.order_id, 'Order ID sudah pernah dibayar; pembayaran ganda dicegah', p_batch);
      v_review := v_review + 1; continue;
    end if;
    if v_o.order_status <> 'SHIPPED' then
      perform private.add_review('PAYMENT_ORDER_NOT_ACTIVE', v_r.order_id, 'Order berstatus ' || v_o.order_status, p_batch);
      v_review := v_review + 1; continue;
    end if;

    select coalesce(sum(cogs_total), 0) into v_total_cogs from order_items where order_ref = v_o.id;
    if v_total_cogs = 0 then
      perform private.add_review('PAYMENT_ZERO_COGS', v_r.order_id,
              'Total COGS = 0, tidak bisa dibagi proporsional. Isi COGS master lalu tangani manual', p_batch);
      v_review := v_review + 1; continue;
    end if;

    v_paid_at := coalesce(v_r.paid_at, now());
    insert into payment_transactions (order_ref, amount, paid_at, batch_id, created_by)
    values (v_o.id, v_r.amt, v_paid_at, p_batch, v_uid) returning id into v_pay;

    with items as (
      select oi.id, oi.cogs_total from order_items oi where oi.order_ref = v_o.id
    ), calc as (
      select id, cogs_total,
             div(v_r.amt * cogs_total, v_total_cogs) as base,
             mod(v_r.amt * cogs_total, v_total_cogs) as rem
        from items
    ), ranked as (
      select *, row_number() over (order by rem desc, id) as rn, sum(base) over () as sb from calc
    ), alloc as (
      select id, cogs_total, base + case when rn <= (v_r.amt - sb) then 1 else 0 end as amt_sku from ranked
    ), ins as (
      insert into payment_allocations (payment_id, order_item_id, cogs_basis, weight, amount)
      select v_pay, id, cogs_total, cogs_total / v_total_cogs, amt_sku from alloc
      returning order_item_id, amount
    )
    insert into finance_transactions
      (order_item_id, order_ref, payment_id, txn_type, order_id, order_date, ship_date,
       sku, variation, qty, uom, cogs, received, txn_date, created_by)
    select oi.id, oi.order_ref, v_pay, 'PENJUALAN', v_o.order_id, v_o.order_date, s.ship_date,
           oi.sku, oi.variation, oi.qty, oi.uom, oi.cogs_total, ins.amount, v_paid_at, v_uid
      from ins
      join order_items oi on oi.id = ins.order_item_id
      join shipments s on s.order_ref = oi.order_ref;

    -- pengaman akhir: total alokasi harus sama persis dengan pendapatan total
    select sum(amount) into v_sum from payment_allocations where payment_id = v_pay;
    if v_sum is distinct from v_r.amt then
      raise exception 'Alokasi pendapatan tidak sama dengan total (order %, alokasi %, total %)',
        v_r.order_id, v_sum, v_r.amt;
    end if;

    update orders set payment_status = 'PAID' where id = v_o.id;
    update review_items set status = 'RESOLVED'
     where order_id = v_r.order_id and kind like 'PAYMENT\_%' and status = 'OPEN';
    v_paid := v_paid + 1;
  end loop;

  update upload_history set status = case when v_review > 0 then 'PARTIAL' else 'PROCESSED' end
   where id = p_batch;

  v_summary := jsonb_build_object('paid', v_paid, 'sent_to_review', v_review);
  perform private.log_processing('PROCESS_PAYMENT', p_batch, v_summary);
  return v_summary;
end $$;

-- =====================================================================
-- 6. PROSES PENGEMBALIAN BARANG  (stok belum berubah sampai dikonfirmasi)
-- =====================================================================
create or replace function public.process_returns(p_batch bigint) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_r record; v_o orders%rowtype;
  v_moved int := 0; v_existing int := 0; v_review int := 0; v_label text;
  v_summary jsonb;
begin
  if (select kind from upload_history where id = p_batch) is distinct from 'RETURN' then
    raise exception 'Batch pengembalian tidak valid'; end if;

  for v_r in
    select data->>'order_id' as order_id, min(data->>'info') as info
      from upload_rows where batch_id = p_batch and error is null
     group by 1 order by min(row_no)
  loop
    select * into v_o from orders where order_id = v_r.order_id for update;
    if not found then
      perform private.add_review('RETURN_UNMATCHED', v_r.order_id, 'Order ID tidak ditemukan di Olah Data', p_batch);
      v_review := v_review + 1; continue;
    end if;
    if v_o.order_status = 'RETURNED' then
      v_existing := v_existing + 1; continue;
    end if;
    -- Order yang sudah dibayar tetap masuk Pesanan Bermasalah dengan label khusus.
    -- Baris Finance yang sudah ada TIDAK diubah otomatis.
    v_label := case when v_o.payment_status = 'PAID'
                    then 'Sudah Dikirim, Sudah Dibayar, Retur' else 'Barang Dikembalikan' end;

    update orders set order_status = 'RETURNED' where id = v_o.id;
    update shipments set shipment_status = 'RETURNED' where order_ref = v_o.id;
    insert into returns (order_ref, info, batch_id, created_by)
    values (v_o.id, v_r.info, p_batch, v_uid) on conflict (order_ref) do nothing;

    insert into problem_orders
      (order_id, resi_no, order_ref, order_item_id, sku, qty, courier, order_date, ship_date,
       problem_type, status_label, batch_id)
    select v_o.order_id, s.resi_no, v_o.id, oi.id, oi.sku, oi.qty, s.courier, v_o.order_date, s.ship_date,
           'RETURNED', v_label, p_batch
      from order_items oi join shipments s on s.order_ref = oi.order_ref
     where oi.order_ref = v_o.id
    on conflict do nothing;

    update review_items set status = 'RESOLVED'
     where order_id = v_r.order_id and kind like 'RETURN\_%' and status = 'OPEN';
    v_moved := v_moved + 1;
  end loop;

  update upload_history set status = case when v_review > 0 then 'PARTIAL' else 'PROCESSED' end
   where id = p_batch;

  v_summary := jsonb_build_object('moved_to_problem', v_moved, 'already_returned', v_existing, 'sent_to_review', v_review);
  perform private.log_processing('PROCESS_RETURNS', p_batch, v_summary);
  return v_summary;
end $$;

-- =====================================================================
-- 7. TINDAKAN PESANAN BERMASALAH
-- =====================================================================

-- A. SUDAH DIKEMBALIKAN -> stok bertambah tepat satu kali
create or replace function public.resolve_returned(p_problem_id bigint) returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_p problem_orders%rowtype; v_oi order_items%rowtype; v_after int;
begin
  select * into v_p from problem_orders where id = p_problem_id for update;
  if not found then raise exception 'Data pesanan bermasalah tidak ditemukan'; end if;
  if not v_p.active then raise exception 'Pesanan ini sudah diselesaikan (%)', v_p.resolution; end if;
  if v_p.problem_type <> 'RETURNED' or v_p.order_item_id is null then
    raise exception 'Hanya barang retur yang dapat dikembalikan ke stok (pesanan batal sebelum kirim tidak pernah mengurangi stok)';
  end if;

  select * into v_oi from order_items where id = v_p.order_item_id for update;
  if v_oi.inventory_status <> 'DEDUCTED' then
    raise exception 'Item sudah diproses stoknya (%)', v_oi.inventory_status;
  end if;

  perform 1 from inventory where product_id = v_oi.product_id for update;
  update inventory set qty = qty + v_oi.qty where product_id = v_oi.product_id returning qty into v_after;

  insert into inventory_transactions
    (product_id, txn_type, qty_change, qty_before, qty_after, uom, note, ref_order_item_id, created_by)
  values (v_oi.product_id, 'RETURN_IN', v_oi.qty, v_after - v_oi.qty, v_after, v_oi.uom,
          'Retur order ' || v_p.order_id, v_oi.id, v_uid);   -- unique index: tidak bisa dua kali

  update order_items set inventory_status = 'RETURNED_TO_STOCK' where id = v_oi.id;
  update problem_orders set active = false, resolution = 'RETURNED_TO_STOCK',
         resolved_at = now(), resolved_by = v_uid where id = v_p.id;
  perform private.refresh_return_status(v_p.order_ref);
  perform private.log_processing('RESOLVE_RETURNED', v_p.id,
          jsonb_build_object('order_id', v_p.order_id, 'sku', v_p.sku, 'qty', v_oi.qty, 'stock_after', v_after));
  return jsonb_build_object('order_id', v_p.order_id, 'sku', v_p.sku, 'qty', v_oi.qty, 'stock_after', v_after);
end $$;

-- B. PENGGANTIAN DANA -> masuk Finance sebagai "Penggantian Dana"
--    Kebijakan akuntansi (default): profit = dana penggantian - COGS item.
create or replace function public.resolve_compensation(p_problem_id bigint, p_amount numeric)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_p problem_orders%rowtype; v_oi order_items%rowtype; v_o orders%rowtype; v_s shipments%rowtype;
begin
  if p_amount is null or p_amount <= 0 then
    raise exception 'Nominal penggantian wajib diisi (lebih dari 0)'; end if;
  if p_amount <> round(p_amount) then
    raise exception 'Nominal penggantian harus rupiah bulat'; end if;

  select * into v_p from problem_orders where id = p_problem_id for update;
  if not found then raise exception 'Data pesanan bermasalah tidak ditemukan'; end if;
  if not v_p.active then raise exception 'Pesanan ini sudah diselesaikan (%)', v_p.resolution; end if;
  if v_p.problem_type <> 'RETURNED' or v_p.order_item_id is null then
    raise exception 'Penggantian dana hanya untuk barang yang sudah terkirim (bukan batal sebelum kirim)';
  end if;

  select * into v_oi from order_items where id = v_p.order_item_id for update;
  if v_oi.inventory_status <> 'DEDUCTED' then
    raise exception 'Item sudah diproses (%)', v_oi.inventory_status; end if;
  select * into v_o from orders where id = v_oi.order_ref;
  select * into v_s from shipments where order_ref = v_oi.order_ref;

  insert into finance_transactions
    (order_item_id, order_ref, txn_type, order_id, order_date, ship_date, sku, variation, qty, uom,
     cogs, received, notes, created_by)
  values (v_oi.id, v_o.id, 'PENGGANTIAN_DANA', v_o.order_id, v_o.order_date, v_s.ship_date,
          v_oi.sku, v_oi.variation, v_oi.qty, v_oi.uom, v_oi.cogs_total, p_amount,
          'Penggantian Barang Hilang', v_uid);

  update order_items set inventory_status = 'WRITTEN_OFF' where id = v_oi.id;   -- barang hilang, stok tidak kembali
  update problem_orders set active = false, resolution = 'COMPENSATED',
         resolved_at = now(), resolved_by = v_uid where id = v_p.id;
  perform private.refresh_return_status(v_p.order_ref);
  perform private.log_processing('RESOLVE_COMPENSATION', v_p.id,
          jsonb_build_object('order_id', v_p.order_id, 'sku', v_p.sku, 'amount', p_amount));
  return jsonb_build_object('order_id', v_p.order_id, 'sku', v_p.sku, 'amount', p_amount,
                            'profit', p_amount - v_oi.cogs_total);
end $$;

-- C. (Tambahan) TUTUP tanpa efek stok/keuangan -- untuk pesanan batal sebelum kirim
create or replace function public.resolve_dismiss(p_problem_id bigint) returns void
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_uid uuid := private.require_staff(); v_p problem_orders%rowtype;
begin
  select * into v_p from problem_orders where id = p_problem_id for update;
  if not found then raise exception 'Data pesanan bermasalah tidak ditemukan'; end if;
  if not v_p.active then raise exception 'Pesanan ini sudah diselesaikan'; end if;
  if v_p.problem_type = 'RETURNED' then
    raise exception 'Barang retur harus diselesaikan dengan "Sudah Dikembalikan" atau "Penggantian Dana"';
  end if;
  update problem_orders set active = false, resolution = 'DISMISSED',
         resolved_at = now(), resolved_by = v_uid where id = v_p.id;
  perform private.log_processing('RESOLVE_DISMISS', v_p.id, jsonb_build_object('order_id', v_p.order_id));
end $$;

-- =====================================================================
-- 8. STOCK: master produk, penambahan, penjualan offline
-- =====================================================================
create or replace function public.upsert_product(
  p_sku text, p_item_name text, p_variation text, p_uom text, p_cogs numeric
) returns bigint
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_uid uuid := private.require_staff(); v_id bigint;
begin
  if nullif(btrim(p_sku), '') is null then raise exception 'SKU wajib diisi'; end if;
  if nullif(btrim(p_item_name), '') is null then raise exception 'Nama item wajib diisi'; end if;
  if p_cogs is null or p_cogs < 0 then raise exception 'COGS per unit tidak valid'; end if;

  select id into v_id from products where upper(sku) = upper(btrim(p_sku));
  if found then
    -- hanya master yang berubah; order_items lama tetap memakai snapshot
    update products set item_name = btrim(p_item_name), variation = nullif(btrim(p_variation), ''),
           uom = coalesce(nullif(btrim(p_uom), ''), uom), cogs_per_unit = p_cogs
     where id = v_id;
  else
    insert into products (sku, item_name, variation, uom, cogs_per_unit)
    values (btrim(p_sku), btrim(p_item_name), nullif(btrim(p_variation), ''),
            coalesce(nullif(btrim(p_uom), ''), 'PCS'), p_cogs)
    returning id into v_id;
  end if;
  return v_id;
end $$;

create or replace function public.add_stock(p_sku text, p_qty integer, p_uom text, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_p products%rowtype; v_after int;
begin
  select * into v_p from products where upper(sku) = upper(btrim(p_sku)) and active;
  if not found then raise exception 'SKU tidak valid: %', p_sku; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Jumlah harus lebih dari 0'; end if;
  if upper(coalesce(nullif(btrim(p_uom), ''), v_p.uom)) <> upper(v_p.uom) then
    raise exception 'UOM tidak sesuai (master: %)', v_p.uom; end if;

  perform 1 from inventory where product_id = v_p.id for update;
  update inventory set qty = qty + p_qty where product_id = v_p.id returning qty into v_after;
  insert into inventory_transactions (product_id, txn_type, qty_change, qty_before, qty_after, uom, note, created_by)
  values (v_p.id, 'STOCK_IN', p_qty, v_after - p_qty, v_after, v_p.uom, p_note, v_uid);
  return jsonb_build_object('sku', v_p.sku, 'qty_before', v_after - p_qty, 'qty_after', v_after);
end $$;

create or replace function public.offline_sale(p_sku text, p_qty integer, p_uom text, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_uid uuid := private.require_staff();
  v_p products%rowtype; v_before int;
begin
  select * into v_p from products where upper(sku) = upper(btrim(p_sku)) and active;
  if not found then raise exception 'SKU tidak valid: %', p_sku; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Jumlah harus lebih dari 0'; end if;
  if upper(coalesce(nullif(btrim(p_uom), ''), v_p.uom)) <> upper(v_p.uom) then
    raise exception 'UOM tidak sesuai (master: %)', v_p.uom; end if;

  select qty into v_before from inventory where product_id = v_p.id for update;   -- kunci baris
  if p_qty > v_before then
    raise exception 'Stok tidak cukup: tersedia %, diminta %', v_before, p_qty; end if;

  update inventory set qty = qty - p_qty where product_id = v_p.id;
  insert into inventory_transactions (product_id, txn_type, qty_change, qty_before, qty_after, uom, note, created_by)
  values (v_p.id, 'OFFLINE_SALE', -p_qty, v_before, v_before - p_qty, v_p.uom, p_note, v_uid);
  return jsonb_build_object('sku', v_p.sku, 'qty_before', v_before, 'qty_after', v_before - p_qty);
end $$;
