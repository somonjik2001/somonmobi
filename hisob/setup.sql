-- =====================================================================
-- SOMONmobi — Ҳисоби мағоза (база барои hisob/index.html)
-- Ин файлро як маротиба дар Supabase → SQL Editor → New query
-- нусха карда, "Run" пахш кунед.
-- Пеш аз Run, ду почтаи электрониро дар охири файл иваз кунед!
-- =====================================================================

-- 1) Кормандон (соҳиб ва шогирд)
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

-- 2) Ҳамаи сабтҳо (фурӯш, харид, хароҷот, қарз, ...)
create table if not exists public.shop_entries (
  id             uuid primary key default gen_random_uuid(),
  day            date not null,
  kind           text not null check (kind in ('sale','purchase','expense','debt_paid','to_owner','cash_in')),
  item           text,
  imei           text,
  qty            integer not null default 1 check (qty > 0),
  price          numeric(12,2) not null default 0 check (price >= 0),
  buy_price      numeric(12,2) not null default 0 check (buy_price >= 0),
  payment        text not null default 'cash' check (payment in ('cash','card','debt')),
  paid           numeric(12,2) not null default 0 check (paid >= 0),
  customer       text,
  customer_phone text,
  note           text,
  created_by     text,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz,
  edit_count     integer not null default 0,
  deleted        boolean not null default false,
  deleted_at     timestamptz,
  deleted_by     text
);
create index if not exists shop_entries_day_idx on public.shop_entries(day);

-- 3) Таърихи тағйирот (танҳо соҳиб мебинад)
create table if not exists public.shop_entry_log (
  id         bigserial primary key,
  entry_id   uuid not null,
  action     text not null,
  changed_by text,
  changed_at timestamptz not null default now(),
  old_row    jsonb,
  new_row    jsonb
);
create index if not exists shop_entry_log_entry_idx on public.shop_entry_log(entry_id);

-- Ҳангоми сабт: муаллиф ва вақтро сервер мегузорад (қалбакӣ кардан мумкин нест)
create or replace function public.shop_entries_before_insert() returns trigger
language plpgsql as $$
begin
  new.created_by := public.shop_email();
  new.created_at := now();
  new.updated_at := null;
  new.edit_count := 0;
  new.deleted    := false;
  new.deleted_at := null;
  new.deleted_by := null;
  return new;
end $$;

drop trigger if exists shop_entries_bi on public.shop_entries;
create trigger shop_entries_bi before insert on public.shop_entries
  for each row execute function public.shop_entries_before_insert();

-- Ҳангоми тағйир: шумораи тағйирот +1, нусхаи кӯҳна ба таърих
create or replace function public.shop_entries_before_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.id         := old.id;
  new.created_by := old.created_by;
  new.created_at := old.created_at;
  new.updated_at := now();
  new.edit_count := old.edit_count + 1;
  if new.deleted and not old.deleted then
    new.deleted_at := now();
    new.deleted_by := public.shop_email();
  elsif not new.deleted then
    new.deleted_at := null;
    new.deleted_by := null;
  else
    new.deleted_at := old.deleted_at;
    new.deleted_by := old.deleted_by;
  end if;
  insert into public.shop_entry_log(entry_id, action, changed_by, old_row, new_row)
  values (old.id,
          case when new.deleted and not old.deleted then 'delete'
               when old.deleted and not new.deleted then 'restore'
               else 'edit' end,
          public.shop_email(), to_jsonb(old), to_jsonb(new));
  return new;
end $$;

drop trigger if exists shop_entries_bu on public.shop_entries;
create trigger shop_entries_bu before update on public.shop_entries
  for each row execute function public.shop_entries_before_update();

create or replace function public.shop_entries_before_delete() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.shop_entry_log(entry_id, action, changed_by, old_row)
  values (old.id, 'purge', public.shop_email(), to_jsonb(old));
  return old;
end $$;

drop trigger if exists shop_entries_bd on public.shop_entries;
create trigger shop_entries_bd before delete on public.shop_entries
  for each row execute function public.shop_entries_before_delete();

alter table public.shop_entries   enable row level security;
alter table public.shop_entry_log enable row level security;

drop policy if exists "entries read"   on public.shop_entries;
drop policy if exists "entries insert" on public.shop_entries;
drop policy if exists "entries update" on public.shop_entries;
drop policy if exists "entries delete" on public.shop_entries;

create policy "entries read" on public.shop_entries
  for select to authenticated using (public.shop_role() is not null);

create policy "entries insert" on public.shop_entries
  for insert to authenticated with check (public.shop_role() is not null);

-- Шогирд сабти худашро танҳо дар давоми 12 соат иваз/нест карда метавонад.
-- Соҳиб ҳамеша.
create policy "entries update" on public.shop_entries
  for update to authenticated
  using (
    public.shop_role() = 'owner'
    or (public.shop_role() = 'seller'
        and created_by = public.shop_email()
        and created_at > now() - interval '12 hours')
  )
  with check (public.shop_role() is not null);

create policy "entries delete" on public.shop_entries
  for delete to authenticated using (public.shop_role() = 'owner');

drop policy if exists "log read" on public.shop_entry_log;
create policy "log read" on public.shop_entry_log
  for select to authenticated using (public.shop_role() = 'owner');

-- 4) Пӯшидани рӯз (пули дар касса шумурдашуда)
create table if not exists public.shop_days (
  day          date primary key,
  cash_counted numeric(12,2) not null default 0,
  note         text,
  closed_by    text,
  closed_at    timestamptz not null default now()
);

create or replace function public.shop_days_stamp() returns trigger
language plpgsql as $$
begin
  new.closed_by := public.shop_email();
  new.closed_at := now();
  return new;
end $$;

drop trigger if exists shop_days_biu on public.shop_days;
create trigger shop_days_biu before insert or update on public.shop_days
  for each row execute function public.shop_days_stamp();

alter table public.shop_days enable row level security;
drop policy if exists "days read"   on public.shop_days;
drop policy if exists "days insert" on public.shop_days;
drop policy if exists "days update" on public.shop_days;
create policy "days read" on public.shop_days
  for select to authenticated using (public.shop_role() is not null);
create policy "days insert" on public.shop_days
  for insert to authenticated with check (public.shop_role() is not null);
create policy "days update" on public.shop_days
  for update to authenticated
  using (public.shop_role() = 'owner'
         or (public.shop_role() = 'seller' and closed_at > now() - interval '12 hours'))
  with check (public.shop_role() is not null);

-- Меҳмонон (бе вуруд) ҳеҷ чизро дида наметавонанд
revoke all on public.shop_staff, public.shop_entries, public.shop_entry_log, public.shop_days from anon;

-- =====================================================================
-- 5) КОРМАНДОН — ИН ДУ САТРРО ИВАЗ КУНЕД (почта бо ҳарфҳои хурд)
--    Ҳамин почтаҳоро дар Authentication → Users → "Add user" низ созед.
-- =====================================================================
insert into public.shop_staff(email, name, role) values
  ('owner@example.com',  'Соҳиб',  'owner'),
  ('seller@example.com', 'Шогирд', 'seller')
on conflict (email) do update set name = excluded.name, role = excluded.role;
