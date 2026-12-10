-- BestieBop: tables, privacy rules and photo storage.
-- Paste all of this into Supabase > SQL Editor > New query, then press Run once.

create extension if not exists pgcrypto;

-- People ---------------------------------------------------------------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 30),
  color text not null default '#3434f0',
  created_at timestamptz not null default now()
);

-- A crew is a group of friends who can see each other's shared closets.
create table if not exists public.crews (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 40),
  code text not null unique,
  created_by uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.crew_members (
  crew_id uuid not null references public.crews(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (crew_id, user_id)
);

-- Clothes ----------------------------------------------------------------
create table if not exists public.items (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references public.profiles(id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  cat text not null check (cat in ('top','bottom','layer','shoes','extra')),
  shape text not null default 'tee',
  c1 text not null default '#3434f0',
  size text not null default '' check (char_length(size) <= 12),
  photo_path text,
  share boolean not null default true,
  created_at timestamptz not null default now()
);

-- Loans: only an item's owner lends it; a borrower can't pass it on.
create table if not exists public.loans (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.items(id) on delete cascade,
  owner uuid not null references public.profiles(id) on delete cascade,
  borrower uuid not null references public.profiles(id) on delete cascade,
  status text not null default 'requested' check (status in ('requested','active','returned','declined','cancelled')),
  due date not null,
  note text not null default '' check (char_length(note) <= 200),
  created_at timestamptz not null default now(),
  approved_at timestamptz,
  returned_at timestamptz
);
create unique index if not exists one_open_loan_per_item on public.loans(item_id) where status in ('requested','active');

create table if not exists public.looks (
  id uuid primary key default gen_random_uuid(),
  owner uuid not null references public.profiles(id) on delete cascade,
  name text not null default 'Look' check (char_length(name) <= 40),
  slots jsonb not null default '{}',
  created_at timestamptz not null default now()
);

-- Helpers ----------------------------------------------------------------
create or replace function public.is_crewmate(other uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select other = auth.uid() or exists (
    select 1 from crew_members a join crew_members b on a.crew_id = b.crew_id
    where a.user_id = auth.uid() and b.user_id = other);
$$;

create or replace function public.my_crew_ids() returns setof uuid
language sql stable security definer set search_path = public as $$
  select crew_id from crew_members where user_id = auth.uid();
$$;

create or replace function public.create_crew(crew_name text) returns public.crews
language plpgsql security definer set search_path = public as $$
declare c crews; new_code text;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  loop
    new_code := 'LEND-' || lpad((floor(random()*10000))::int::text, 4, '0');
    exit when not exists (select 1 from crews where code = new_code);
  end loop;
  insert into crews(name, code, created_by) values (trim(crew_name), new_code, auth.uid()) returning * into c;
  insert into crew_members(crew_id, user_id) values (c.id, auth.uid());
  return c;
end $$;

create or replace function public.join_crew(join_code text) returns public.crews
language plpgsql security definer set search_path = public as $$
declare c crews;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  select * into c from crews where code = upper(trim(join_code));
  if c.id is null then raise exception 'That code didn''t match a crew'; end if;
  insert into crew_members(crew_id, user_id) values (c.id, auth.uid()) on conflict do nothing;
  return c;
end $$;

create or replace function public.leave_crew(target uuid) returns void
language sql security definer set search_path = public as $$
  delete from crew_members where crew_id = target and user_id = auth.uid();
$$;

create or replace function public.request_loan(target_item uuid, due_on date, msg text) returns public.loans
language plpgsql security definer set search_path = public as $$
declare it items; l loans;
begin
  select * into it from items where id = target_item;
  if it.id is null or not it.share or it.owner = auth.uid() or not is_crewmate(it.owner) then
    raise exception 'You can''t borrow that item';
  end if;
  if due_on <= current_date then raise exception 'Pick a return date after today'; end if;
  insert into loans(item_id, owner, borrower, due, note)
    values (it.id, it.owner, auth.uid(), due_on, left(coalesce(msg,''), 200)) returning * into l;
  return l;
exception when unique_violation then
  raise exception 'Someone already has or asked for that item';
end $$;

create or replace function public.update_loan(target uuid, action text, new_due date default null) returns public.loans
language plpgsql security definer set search_path = public as $$
declare l loans;
begin
  select * into l from loans where id = target;
  if l.id is null then raise exception 'Loan not found'; end if;
  if new_due is not null and new_due <= current_date then raise exception 'Pick a return date after today'; end if;
  if action = 'approve' and l.owner = auth.uid() and l.status = 'requested' then
    update loans set status = 'active', approved_at = now(), due = coalesce(new_due, due) where id = target returning * into l;
  elsif action = 'decline' and l.owner = auth.uid() and l.status = 'requested' then
    update loans set status = 'declined' where id = target returning * into l;
  elsif action = 'cancel' and l.borrower = auth.uid() and l.status = 'requested' then
    update loans set status = 'cancelled' where id = target returning * into l;
  elsif action = 'returned' and auth.uid() in (l.owner, l.borrower) and l.status = 'active' then
    update loans set status = 'returned', returned_at = now() where id = target returning * into l;
  elsif action = 'extend' and l.owner = auth.uid() and l.status = 'active' and new_due is not null then
    update loans set due = new_due where id = target returning * into l;
  else
    raise exception 'That change isn''t allowed';
  end if;
  return l;
end $$;

-- Privacy rules ------------------------------------------------------------
alter table public.profiles enable row level security;
alter table public.crews enable row level security;
alter table public.crew_members enable row level security;
alter table public.items enable row level security;
alter table public.loans enable row level security;
alter table public.looks enable row level security;

drop policy if exists "see crewmates" on public.profiles;
create policy "see crewmates" on public.profiles for select using (is_crewmate(id) or exists (
  select 1 from loans l where auth.uid() in (l.owner, l.borrower) and profiles.id in (l.owner, l.borrower)));
drop policy if exists "make own profile" on public.profiles;
create policy "make own profile" on public.profiles for insert with check (id = auth.uid());
drop policy if exists "edit own profile" on public.profiles;
create policy "edit own profile" on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "see my crews" on public.crews;
create policy "see my crews" on public.crews for select using (id in (select public.my_crew_ids()));

drop policy if exists "see my crews' members" on public.crew_members;
create policy "see my crews' members" on public.crew_members for select using (crew_id in (select public.my_crew_ids()));

drop policy if exists "see own and crew items" on public.items;
create policy "see own and crew items" on public.items for select using (owner = auth.uid() or (share and is_crewmate(owner)) or exists (
  select 1 from loans l where l.item_id = items.id and auth.uid() in (l.owner, l.borrower)));
drop policy if exists "add own items" on public.items;
create policy "add own items" on public.items for insert with check (owner = auth.uid());
drop policy if exists "edit own items" on public.items;
create policy "edit own items" on public.items for update using (owner = auth.uid()) with check (owner = auth.uid());
drop policy if exists "remove own items" on public.items;
create policy "remove own items" on public.items for delete using (owner = auth.uid());

drop policy if exists "see my loans" on public.loans;
create policy "see my loans" on public.loans for select using (auth.uid() in (owner, borrower));

drop policy if exists "own looks" on public.looks;
create policy "own looks" on public.looks for all using (owner = auth.uid()) with check (owner = auth.uid());

revoke execute on function public.create_crew(text), public.join_crew(text), public.leave_crew(uuid),
  public.request_loan(uuid, date, text), public.update_loan(uuid, text, date) from anon, public;
grant execute on function public.create_crew(text), public.join_crew(text), public.leave_crew(uuid),
  public.request_loan(uuid, date, text), public.update_loan(uuid, text, date), public.is_crewmate(uuid), public.my_crew_ids() to authenticated;

-- Photos: a private folder per person, visible only to their crews ---------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('photos', 'photos', false, 2097152, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

drop policy if exists "upload own photos" on storage.objects;
create policy "upload own photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'photos' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "see crew photos" on storage.objects;
create policy "see crew photos" on storage.objects for select to authenticated
  using (bucket_id = 'photos' and public.is_crewmate(((storage.foldername(name))[1])::uuid));
drop policy if exists "remove own photos" on storage.objects;
create policy "remove own photos" on storage.objects for delete to authenticated
  using (bucket_id = 'photos' and (storage.foldername(name))[1] = auth.uid()::text);
