-- =====================================================================
-- ҲИСОБ — базаи барнома
-- Supabase → SQL Editor → New query → ин файлро пурра нусха кунед → Run
-- Пеш аз Run, ду почтаро дар қисми 7 (охир) санҷед.
-- Агар дубора Run кунед, ҳеҷ чиз вайрон намешавад.
-- =====================================================================

-- 1) Кормандон
create table if not exists public.shop_staff (
  email text primary key,
  name  text not null,
  role  text not null check (role in ('owner','seller'))
);

create or replace function public.shop_email() returns text
language sql stable as $$
  select lower(coalesce(auth.jwt() ->> 'email', ''))
$$;

create or replace function public.shop_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.shop_staff where email = public.shop_email()
$$;

alter table public.shop_staff enable row level security;
drop policy if exists "staff read" on public.shop_staff;
create policy "staff read" on public.shop_staff
  for select to authenticated using (public.shop_role() is not null);

-- 2) Таърихи тағйирот (танҳо соҳиб мебинад)
create table if not exists public.shop_log (
  id         bigserial primary key,
  tbl        text not null,
  row_id     text not null,
  action     text not null,
  changed_by text,
  changed_at timestamptz not null default now(),
  old_row    jsonb,
  new_row    jsonb
);
alter table public.shop_log enable row level security;
drop policy if exists "log read" on public.shop_log;
create policy "log read" on public.shop_log
  for select to authenticated using (public.shop_role() = 'owner');

-- 3) Телефонҳо / мол (ҳар сатр = як дона)
create table if not exists public.shop_items (
  id             uuid primary key default gen_random_uuid(),
  model          text not null,
  imei           text,
  buy_price      numeric(12,2) not null default 0 check (buy_price >= 0),
  bought_day     date not null,
  supplier       text,
  buy_payment    text not null default 'cash' check (buy_payment in ('cash','card','none')),
  quick          boolean not null default false,
  note           text,
  sold           boolean not null default false,
  sell_price     numeric(12,2),
  sold_day       date,
  payment        text check (payment in ('cash','card','debt')),
  paid           numeric(12,2) not null default 0,
  customer       text,
  customer_phone text,
  sale_note      text,
  sold_at        timestamptz,
  sold_by        text,
  created_by     text,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz,
  edit_count     integer not null default 0,
  deleted        boolean not null default false,
  deleted_at     timestamptz,
  deleted_by     text
);
alter table public.shop_items add column if not exists quick boolean not null default false;
create index if not exists shop_items_bought_idx on public.shop_items(bought_day);
create index if not exists shop_items_sold_idx   on public.shop_items(sold_day);

-- 4) Пул: хароҷот, пул ба соҳиб, пули ворид, гирифтани қарз
create table if not exists public.shop_cash (
  id         uuid primary key default gen_random_uuid(),
  day        date not null,
  kind       text not null check (kind in ('expense','to_owner','cash_in','debt_paid')),
  amount     numeric(12,2) not null check (amount >= 0),
  payment    text not null default 'cash' check (payment in ('cash','card')),
  item_id    uuid references public.shop_items(id),
  note       text,
  created_by text,
  created_at timestamptz not null default now(),
  updated_at timestamptz,
  edit_count integer not null default 0,
  deleted    boolean not null default false,
  deleted_at timestamptz,
  deleted_by text
);
create index if not exists shop_cash_day_idx on public.shop_cash(day);

-- 5) Пӯшидани рӯз ва суратҳо
create table if not exists public.shop_days (
  day          date primary key,
  cash_counted numeric(12,2) not null default 0,
  note         text,
  closed_by    text,
  closed_at    timestamptz not null default now()
);

create table if not exists public.shop_photos (
  id         uuid primary key default gen_random_uuid(),
  day        date not null,
  path       text not null,
  note       text,
  created_by text,
  created_at timestamptz not null default now()
);
create index if not exists shop_photos_day_idx on public.shop_photos(day);

-- ---------------------------------------------------------------------
-- Триггерҳо: муаллиф/вақтро сервер мегузорад; шогирд пас аз 12 соат
-- сабтро иваз карда наметавонад; ҳар тағйир ба таърих меравад.
-- ---------------------------------------------------------------------
create or replace function public.shop_before_insert() returns trigger
language plpgsql as $$
begin
  new.created_by := public.shop_email();
  new.created_at := now();
  new.updated_at := null;
  new.edit_count := 0;
  new.deleted    := false;
  new.deleted_at := null;
  new.deleted_by := null;
  if tg_table_name = 'shop_items' then
    if new.sold then
      new.sold_at := now();
      new.sold_by := public.shop_email();
    else
      new.sold_at := null;
      new.sold_by := null;
    end if;
  end if;
  return new;
end $$;

create or replace function public.shop_items_before_update() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  r text := public.shop_role();
  late interval := interval '12 hours';
begin
  new.id := old.id; new.created_by := old.created_by; new.created_at := old.created_at;
  if r = 'seller' then
    if old.deleted then
      raise exception 'Танҳо соҳиб метавонад';
    end if;
    if old.sold and old.sold_at < now() - late then
      raise exception 'Вақти тағйир гузашт (12 соат). Ба соҳиб гӯед.';
    end if;
    if old.created_at < now() - late and
       (new.model, new.imei, new.buy_price, new.bought_day, new.supplier, new.buy_payment)
       is distinct from
       (old.model, old.imei, old.buy_price, old.bought_day, old.supplier, old.buy_payment) then
      raise exception 'Харидро пас аз 12 соат танҳо соҳиб иваз мекунад.';
    end if;
    if new.deleted and old.created_at < now() - late then
      raise exception 'Пас аз 12 соат танҳо соҳиб нест мекунад.';
    end if;
  end if;
  if new.sold and not old.sold then
    new.sold_at := now(); new.sold_by := public.shop_email();
  elsif not new.sold then
    new.sold_at := null; new.sold_by := null;
  else
    new.sold_at := old.sold_at; new.sold_by := old.sold_by;
  end if;
  if new.deleted and not old.deleted then
    new.deleted_at := now(); new.deleted_by := public.shop_email();
  elsif not new.deleted then
    new.deleted_at := null; new.deleted_by := null;
  else
    new.deleted_at := old.deleted_at; new.deleted_by := old.deleted_by;
  end if;
  new.updated_at := now();
  new.edit_count := old.edit_count + 1;
  insert into public.shop_log(tbl,row_id,action,changed_by,old_row,new_row)
  values ('items', old.id::text,
          case when new.deleted and not old.deleted then 'delete'
               when old.deleted and not new.deleted then 'restore'
               when new.sold and not old.sold then 'sell'
               when old.sold and not new.sold then 'unsell'
               else 'edit' end,
          public.shop_email(), to_jsonb(old), to_jsonb(new));
  return new;
end $$;

create or replace function public.shop_cash_before_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.id := old.id; new.created_by := old.created_by; new.created_at := old.created_at;
  if public.shop_role() = 'seller' and (old.deleted or old.created_at < now() - interval '12 hours') then
    raise exception 'Пас аз 12 соат танҳо соҳиб иваз мекунад.';
  end if;
  if new.deleted and not old.deleted then
    new.deleted_at := now(); new.deleted_by := public.shop_email();
  elsif not new.deleted then
    new.deleted_at := null; new.deleted_by := null;
  else
    new.deleted_at := old.deleted_at; new.deleted_by := old.deleted_by;
  end if;
  new.updated_at := now();
  new.edit_count := old.edit_count + 1;
  insert into public.shop_log(tbl,row_id,action,changed_by,old_row,new_row)
  values ('cash', old.id::text,
          case when new.deleted and not old.deleted then 'delete'
               when old.deleted and not new.deleted then 'restore' else 'edit' end,
          public.shop_email(), to_jsonb(old), to_jsonb(new));
  return new;
end $$;

create or replace function public.shop_before_delete() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.shop_log(tbl,row_id,action,changed_by,old_row)
  values (replace(tg_table_name,'shop_',''), old.id::text, 'purge', public.shop_email(), to_jsonb(old));
  return old;
end $$;

create or replace function public.shop_days_stamp() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' then
    if public.shop_role() = 'seller' and old.closed_at < now() - interval '12 hours' then
      raise exception 'Рӯз пӯшида шудааст. Ба соҳиб гӯед.';
    end if;
    insert into public.shop_log(tbl,row_id,action,changed_by,old_row,new_row)
    values ('days', old.day::text, 'edit', public.shop_email(), to_jsonb(old), to_jsonb(new));
  end if;
  new.closed_by := public.shop_email();
  new.closed_at := now();
  return new;
end $$;

create or replace function public.shop_photos_stamp() returns trigger
language plpgsql as $$
begin
  new.created_by := public.shop_email();
  new.created_at := now();
  return new;
end $$;

drop trigger if exists shop_items_bi on public.shop_items;
drop trigger if exists shop_items_bu on public.shop_items;
drop trigger if exists shop_items_bd on public.shop_items;
create trigger shop_items_bi before insert on public.shop_items for each row execute function public.shop_before_insert();
create trigger shop_items_bu before update on public.shop_items for each row execute function public.shop_items_before_update();
create trigger shop_items_bd before delete on public.shop_items for each row execute function public.shop_before_delete();

drop trigger if exists shop_cash_bi on public.shop_cash;
drop trigger if exists shop_cash_bu on public.shop_cash;
drop trigger if exists shop_cash_bd on public.shop_cash;
create trigger shop_cash_bi before insert on public.shop_cash for each row execute function public.shop_before_insert();
create trigger shop_cash_bu before update on public.shop_cash for each row execute function public.shop_cash_before_update();
create trigger shop_cash_bd before delete on public.shop_cash for each row execute function public.shop_before_delete();

drop trigger if exists shop_days_biu on public.shop_days;
create trigger shop_days_biu before insert or update on public.shop_days for each row execute function public.shop_days_stamp();

drop trigger if exists shop_photos_bi on public.shop_photos;
create trigger shop_photos_bi before insert on public.shop_photos for each row execute function public.shop_photos_stamp();

-- ---------------------------------------------------------------------
-- 6) Дастрасӣ (RLS)
-- ---------------------------------------------------------------------
alter table public.shop_items  enable row level security;
alter table public.shop_cash   enable row level security;
alter table public.shop_days   enable row level security;
alter table public.shop_photos enable row level security;

do $$
declare t text;
begin
  foreach t in array array['shop_items','shop_cash','shop_days','shop_photos'] loop
    execute format('drop policy if exists "staff select" on public.%I', t);
    execute format('drop policy if exists "staff insert" on public.%I', t);
    execute format('drop policy if exists "staff update" on public.%I', t);
    execute format('drop policy if exists "owner delete" on public.%I', t);
    execute format('create policy "staff select" on public.%I for select to authenticated using (public.shop_role() is not null)', t);
    execute format('create policy "staff insert" on public.%I for insert to authenticated with check (public.shop_role() is not null)', t);
    if t <> 'shop_photos' then
      execute format('create policy "staff update" on public.%I for update to authenticated using (public.shop_role() is not null) with check (public.shop_role() is not null)', t);
    end if;
    execute format('create policy "owner delete" on public.%I for delete to authenticated using (public.shop_role() = ''owner'')', t);
  end loop;
end $$;

revoke all on public.shop_staff, public.shop_log, public.shop_items, public.shop_cash,
              public.shop_days, public.shop_photos from anon;

-- Ҷои суратҳо (пинҳон, танҳо барои кормандон)
insert into storage.buckets (id, name, public)
values ('hisob-photos', 'hisob-photos', false)
on conflict (id) do nothing;

drop policy if exists "hisob photos read"   on storage.objects;
drop policy if exists "hisob photos upload" on storage.objects;
drop policy if exists "hisob photos delete" on storage.objects;
create policy "hisob photos read" on storage.objects for select to authenticated
  using (bucket_id = 'hisob-photos' and public.shop_role() is not null);
create policy "hisob photos upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'hisob-photos' and public.shop_role() is not null);
create policy "hisob photos delete" on storage.objects for delete to authenticated
  using (bucket_id = 'hisob-photos' and public.shop_role() = 'owner');

-- =====================================================================
-- 7) КОРМАНДОН. Ин почтаҳо бояд бо почтаҳои дар Authentication → Users
--    сохташуда ва бо hisob/index.html (CFG) якхела бошанд.
-- =====================================================================
insert into public.shop_staff(email, name, role) values
  ('sohib.hisob@example.com',   'Соҳиб',  'owner'),
  ('shogird.hisob@example.com', 'Шогирд', 'seller')
on conflict (email) do update set name = excluded.name, role = excluded.role;
