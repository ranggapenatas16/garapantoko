-- =====================================================================
-- INTEGRATED BUSINESS MANAGEMENT SYSTEM  -  0001_schema.sql
-- Skema inti PostgreSQL / Supabase.
-- Aturan uang: numeric (bukan float). Pendapatan/dana = rupiah bulat
-- numeric(18,0); COGS = numeric(18,2).
-- =====================================================================

create schema if not exists private;

-- ---------------------------------------------------------------------
-- Helper umum
-- ---------------------------------------------------------------------
create or replace function private.touch_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

-- ---------------------------------------------------------------------
-- users (profil aplikasi, terhubung ke Supabase Auth)
-- ---------------------------------------------------------------------
create table public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  full_name   text,
  role        text not null default 'staff' check (role in ('owner','staff')),
  active      boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create trigger trg_profiles_touch before update on public.profiles
  for each row execute function private.touch_updated_at();

-- Pengguna pertama otomatis menjadi owner aktif. Pengguna berikutnya
-- NONAKTIF sampai owner mengaktifkan (matikan "Allow new users to sign up"
-- di Supabase Auth untuk keamanan penuh).
create or replace function private.handle_new_user() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare v_first boolean;
begin
  select not exists (select 1 from public.profiles) into v_first;
  insert into public.profiles (id, full_name, role, active)
  values (new.id,
          coalesce(new.raw_user_meta_data->>'full_name', new.email),
          case when v_first then 'owner' else 'staff' end,
          v_first);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function private.handle_new_user();

create or replace function private.is_staff() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.profiles where id = auth.uid() and active)
$$;
create or replace function private.is_owner() returns boolean
language sql stable security definer set search_path = public, pg_temp as $$
  select exists (select 1 from public.profiles
                 where id = auth.uid() and active and role = 'owner')
$$;
create or replace function private.require_staff() returns uuid
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare v uuid := auth.uid();
begin
  if v is null or not exists (select 1 from public.profiles where id = v and active) then
    raise exception 'Akses ditolak: belum login atau akun belum aktif' using errcode = '42501';
  end if;
  return v;
end $$;

-- ---------------------------------------------------------------------
-- products (master SKU + COGS saat ini) & inventory (stok saat ini)
-- ---------------------------------------------------------------------
create table public.products (
  id             bigint generated always as identity primary key,
  sku            text not null,
  item_name      text not null,
  variation      text,
  uom            text not null default 'PCS',
  cogs_per_unit  numeric(18,2) not null check (cogs_per_unit >= 0),
  active         boolean not null default true,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
create unique index products_sku_uq on public.products (upper(sku));
create trigger trg_products_touch before update on public.products
  for each row execute function private.touch_updated_at();

create table public.inventory (
  product_id  bigint primary key references public.products(id),
  qty         integer not null default 0 check (qty >= 0),
  updated_at  timestamptz not null default now()
);
create trigger trg_inventory_touch before update on public.inventory
  for each row execute function private.touch_updated_at();

create or replace function private.create_inventory_row() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  insert into public.inventory (product_id, qty) values (new.id, 0);
  return new;
end $$;
create trigger trg_products_inventory after insert on public.products
  for each row execute function private.create_inventory_row();

-- ---------------------------------------------------------------------
-- Upload & log
-- ---------------------------------------------------------------------
create table public.upload_history (
  id          bigint generated always as identity primary key,
  kind        text not null check (kind in ('RESI','SHIPPED','PAYMENT','RETURN')),
  file_name   text not null,
  file_hash   text not null,
  mapping     jsonb not null default '{}',
  status      text not null default 'STAGED' check (status in ('STAGED','PARTIAL','PROCESSED')),
  total_rows  integer not null default 0,
  valid_rows  integer not null default 0,
  error_rows  integer not null default 0,
  created_by  uuid references auth.users(id),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create unique index upload_history_processed_uq
  on public.upload_history (kind, file_hash) where status = 'PROCESSED';
create trigger trg_upload_touch before update on public.upload_history
  for each row execute function private.touch_updated_at();

create table public.upload_rows (
  id        bigint generated always as identity primary key,
  batch_id  bigint not null references public.upload_history(id),
  row_no    integer not null,
  data      jsonb not null,
  error     text
);
create index upload_rows_batch_idx on public.upload_rows (batch_id, row_no);

create table public.match_runs (
  id               bigint generated always as identity primary key,
  resi_batch_id    bigint not null references public.upload_history(id),
  shipped_batch_id bigint not null references public.upload_history(id),
  summary          jsonb not null default '{}',
  created_by       uuid references auth.users(id),
  created_at       timestamptz not null default now()
);

create table public.match_results (
  id               bigint generated always as identity primary key,
  run_id           bigint not null references public.match_runs(id),
  order_id         text not null,
  resi_no          text,
  shipped_resi_no  text,
  category         text not null check (category in
                    ('MATCHED','CANCELLED','RESI_MISMATCH','RESI_CONFLICT','SHIPPED_NOT_IN_RESI')),
  processed        boolean not null default false,
  created_at       timestamptz not null default now()
);
create index match_results_run_idx on public.match_results (run_id, category);

-- Daftar pengecekan manual (resi beda, SKU tidak ada, stok kurang, pembayaran/retur tidak cocok, dst.)
create table public.review_items (
  id          bigint generated always as identity primary key,
  kind        text not null,
  order_id    text not null,
  detail      text,
  batch_id    bigint references public.upload_history(id),
  status      text not null default 'OPEN' check (status in ('OPEN','RESOLVED')),
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  unique (kind, order_id, batch_id)
);
create trigger trg_review_touch before update on public.review_items
  for each row execute function private.touch_updated_at();

create table public.processing_logs (
  id          bigint generated always as identity primary key,
  action      text not null,
  batch_id    bigint,
  summary     jsonb not null default '{}',
  created_by  uuid,
  created_at  timestamptz not null default now()
);

create table public.audit_logs (
  id          bigint generated always as identity primary key,
  actor       uuid,
  action      text not null,
  table_name  text,
  record_id   text,
  old_data    jsonb,
  new_data    jsonb,
  created_at  timestamptz not null default now()
);
create index audit_logs_table_idx on public.audit_logs (table_name, record_id);

-- ---------------------------------------------------------------------
-- Transaksi inti. Status DIPISAH per siklus hidup:
--   orders.order_status, shipments.shipment_status, orders.payment_status,
--   returns.return_status, order_items.inventory_status
-- ---------------------------------------------------------------------
create table public.orders (
  id              bigint generated always as identity primary key,   -- identitas transaksi permanen
  order_id        text not null unique,
  order_date      timestamptz,
  order_status    text not null default 'SHIPPED' check (order_status in ('SHIPPED','RETURNED')),
  payment_status  text not null default 'UNPAID'  check (payment_status in ('UNPAID','PAID')),
  source_batch_id bigint references public.upload_history(id),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create index orders_date_idx on public.orders (order_date);
create trigger trg_orders_touch before update on public.orders
  for each row execute function private.touch_updated_at();

create table public.shipments (
  id               bigint generated always as identity primary key,
  order_ref        bigint not null unique references public.orders(id),
  resi_no          text not null,
  courier          text,
  ship_date        timestamptz,
  shipment_status  text not null default 'SHIPPED' check (shipment_status in ('SHIPPED','RETURNED')),
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);
create index shipments_resi_idx on public.shipments (resi_no);
create index shipments_date_idx on public.shipments (ship_date);
create trigger trg_shipments_touch before update on public.shipments
  for each row execute function private.touch_updated_at();

create table public.order_items (
  id                         bigint generated always as identity primary key,
  order_ref                  bigint not null references public.orders(id),
  product_id                 bigint not null references public.products(id),
  sku                        text not null,
  variation                  text,
  qty                        integer not null check (qty > 0),
  uom                        text,
  cogs_per_unit_snapshot     numeric(18,2) not null check (cogs_per_unit_snapshot >= 0),  -- SNAPSHOT
  cogs_total                 numeric(18,2) generated always as (cogs_per_unit_snapshot * qty) stored,
  inventory_status           text not null default 'DEDUCTED'
                             check (inventory_status in ('DEDUCTED','RETURNED_TO_STOCK','WRITTEN_OFF')),
  created_at                 timestamptz not null default now(),
  updated_at                 timestamptz not null default now()
);
create unique index order_items_uq on public.order_items (order_ref, upper(sku), coalesce(variation, ''));
create index order_items_order_idx on public.order_items (order_ref);
create trigger trg_order_items_touch before update on public.order_items
  for each row execute function private.touch_updated_at();

create table public.inventory_transactions (
  id                  bigint generated always as identity primary key,
  product_id          bigint not null references public.products(id),
  txn_type            text not null check (txn_type in ('STOCK_IN','OFFLINE_SALE','ONLINE_SALE','RETURN_IN')),
  qty_change          integer not null check (qty_change <> 0),
  qty_before          integer not null,
  qty_after           integer not null check (qty_after >= 0),
  uom                 text,
  note                text,
  ref_order_item_id   bigint references public.order_items(id),
  txn_date            timestamptz not null default now(),
  created_by          uuid,
  created_at          timestamptz not null default now()
);
-- Mencegah stok keluar / stok retur masuk dua kali untuk item yang sama
create unique index inv_txn_online_once on public.inventory_transactions (ref_order_item_id)
  where txn_type = 'ONLINE_SALE';
create unique index inv_txn_return_once on public.inventory_transactions (ref_order_item_id)
  where txn_type = 'RETURN_IN';
create index inv_txn_product_idx on public.inventory_transactions (product_id, txn_date);

create table public.payment_transactions (
  id          bigint generated always as identity primary key,
  order_ref   bigint not null unique references public.orders(id),   -- satu order hanya bisa dibayar sekali
  amount      numeric(18,0) not null check (amount >= 0),
  paid_at     timestamptz not null default now(),
  batch_id    bigint references public.upload_history(id),
  created_by  uuid,
  created_at  timestamptz not null default now()
);

create table public.payment_allocations (
  id             bigint generated always as identity primary key,
  payment_id     bigint not null references public.payment_transactions(id),
  order_item_id  bigint not null unique references public.order_items(id),
  cogs_basis     numeric(18,2) not null,
  weight         numeric(20,12) not null,
  amount         numeric(18,0) not null check (amount >= 0),
  created_at     timestamptz not null default now()
);

create table public.returns (
  id             bigint generated always as identity primary key,
  order_ref      bigint not null unique references public.orders(id),
  return_status  text not null default 'REPORTED' check (return_status in ('REPORTED','RESOLVED')),
  info           text,
  reported_at    timestamptz not null default now(),
  batch_id       bigint references public.upload_history(id),
  created_by     uuid,
  updated_at     timestamptz not null default now()
);
create trigger trg_returns_touch before update on public.returns
  for each row execute function private.touch_updated_at();

create table public.problem_orders (
  id             bigint generated always as identity primary key,
  order_id       text not null,
  resi_no        text,
  order_ref      bigint references public.orders(id),
  order_item_id  bigint references public.order_items(id),
  sku            text,
  qty            integer,
  courier        text,
  order_date     timestamptz,
  ship_date      timestamptz,
  problem_type   text not null check (problem_type in ('CANCELLED_BEFORE_SHIPMENT','RETURNED','OTHER')),
  status_label   text not null,
  active         boolean not null default true,
  resolution     text check (resolution in ('RETURNED_TO_STOCK','COMPENSATED','DISMISSED')),
  resolved_at    timestamptz,
  resolved_by    uuid,
  batch_id       bigint references public.upload_history(id),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
create unique index problem_orders_uq
  on public.problem_orders (order_id, problem_type, coalesce(sku, ''));
create index problem_orders_active_idx on public.problem_orders (active);
create trigger trg_problem_touch before update on public.problem_orders
  for each row execute function private.touch_updated_at();

create table public.finance_transactions (
  id             bigint generated always as identity primary key,
  order_item_id  bigint not null references public.order_items(id),
  order_ref      bigint not null references public.orders(id),
  payment_id     bigint references public.payment_transactions(id),
  txn_type       text not null check (txn_type in ('PENJUALAN','PENGGANTIAN_DANA')),
  order_id       text not null,
  order_date     timestamptz,
  ship_date      timestamptz,
  sku            text not null,
  variation      text,
  qty            integer not null,
  uom            text,
  cogs           numeric(18,2) not null,
  received       numeric(18,0) not null,
  profit         numeric(18,2) generated always as (received - cogs) stored,
  profit_pct     numeric(20,6) generated always as
                   (case when cogs = 0 then null else round((received - cogs) / cogs * 100, 6) end) stored,
  notes          text,
  txn_date       timestamptz not null default now(),
  created_by     uuid,
  created_at     timestamptz not null default now(),
  unique (order_item_id, txn_type)
);
create index finance_date_idx on public.finance_transactions (txn_date);
create index finance_order_idx on public.finance_transactions (order_id);

-- ---------------------------------------------------------------------
-- Audit trail & perlindungan histori
-- ---------------------------------------------------------------------
create or replace function private.audit_row() returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare j jsonb := to_jsonb(coalesce(new, old));
begin
  insert into public.audit_logs (actor, action, table_name, record_id, old_data, new_data)
  values (auth.uid(), tg_op, tg_table_name,
          coalesce(j->>'id', j->>'product_id'),
          case when tg_op in ('UPDATE','DELETE') then to_jsonb(old) end,
          case when tg_op in ('INSERT','UPDATE') then to_jsonb(new) end);
  return coalesce(new, old);
end $$;

do $$
declare t text;
begin
  foreach t in array array['products','orders','problem_orders','finance_transactions',
                           'payment_transactions','returns','profiles'] loop
    execute format('create trigger trg_audit_%1$s after insert or update or delete on public.%1$I
                    for each row execute function private.audit_row()', t);
  end loop;
end $$;

create or replace function private.forbid_delete() returns trigger
language plpgsql as $$
begin
  raise exception 'Transaksi historis tidak boleh dihapus (%). Gunakan status dan audit trail.', tg_table_name;
end $$;
create or replace function private.forbid_change() returns trigger
language plpgsql as $$
begin
  raise exception 'Data % bersifat immutable (tidak boleh diubah/dihapus).', tg_table_name;
end $$;

do $$
declare t text;
begin
  foreach t in array array['orders','order_items','shipments','returns','problem_orders','products'] loop
    execute format('create trigger trg_nodelete_%1$s before delete on public.%1$I
                    for each row execute function private.forbid_delete()', t);
  end loop;
  foreach t in array array['audit_logs','inventory_transactions','finance_transactions',
                           'payment_transactions','payment_allocations'] loop
    execute format('create trigger trg_immutable_%1$s before update or delete on public.%1$I
                    for each row execute function private.forbid_change()', t);
  end loop;
end $$;
