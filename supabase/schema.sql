-- Bar Counter System database (Supabase). Rebuilt Dec 2026.
-- Run in the SQL editor of a new Supabase project, then turn on auto-confirm for email sign-ups.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.bars (
  id uuid primary key default gen_random_uuid(),
  name text not null default 'My Bar',
  created_at timestamptz not null default now()
);

create table if not exists public.bar_members (
  bar_id uuid not null references public.bars(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null check (role in ('admin','viewer')),
  email text,
  created_at timestamptz not null default now(),
  primary key (bar_id, user_id)
);
create unique index if not exists bar_members_user on public.bar_members(user_id);

create table if not exists public.bar_docs (
  bar_id uuid not null references public.bars(id) on delete cascade,
  path text not null,
  data jsonb,
  deleted boolean not null default false,
  updated_at timestamptz not null default now(),
  updated_by uuid,
  primary key (bar_id, path)
);
create index if not exists bar_docs_bills on public.bar_docs(bar_id, path text_pattern_ops);

create table if not exists public.bar_audit (
  id bigserial primary key,
  bar_id uuid not null references public.bars(id) on delete cascade,
  at timestamptz not null default now(),
  user_id uuid,
  email text,
  action text not null,
  path text,
  before jsonb,
  after jsonb
);
create index if not exists bar_audit_bar on public.bar_audit(bar_id, id desc);

create or replace function public.bar_audit_lock() returns trigger language plpgsql as $$
begin raise exception 'The change history cannot be changed'; end $$;
drop trigger if exists bar_audit_no_change on public.bar_audit;
create trigger bar_audit_no_change before update or delete on public.bar_audit
  for each row execute function public.bar_audit_lock();

alter table public.bars enable row level security;
alter table public.bar_members enable row level security;
alter table public.bar_docs enable row level security;
alter table public.bar_audit enable row level security;

create or replace function public.bar_role(p_bar uuid) returns text
language sql stable security definer set search_path = public as $$
  select role from bar_members where bar_id = p_bar and user_id = auth.uid()
$$;
create or replace function public.bar_my_email() returns text
language sql stable security definer set search_path = public, auth as $$
  select email::text from auth.users where id = auth.uid()
$$;

drop policy if exists bars_read on public.bars;
create policy bars_read on public.bars for select to authenticated using (public.bar_role(id) is not null);
drop policy if exists members_read on public.bar_members;
create policy members_read on public.bar_members for select to authenticated using (user_id = auth.uid());
drop policy if exists docs_read on public.bar_docs;
create policy docs_read on public.bar_docs for select to authenticated using (public.bar_role(bar_id) is not null);
drop policy if exists audit_read on public.bar_audit;
create policy audit_read on public.bar_audit for select to authenticated using (public.bar_role(bar_id) = 'admin');

do $$ begin
  alter publication supabase_realtime add table public.bar_docs;
exception when duplicate_object then null; end $$;
alter table public.bar_docs replica identity full;

create or replace function public.bar_exists() returns boolean
language sql stable security definer set search_path = public as $$ select exists(select 1 from bars) $$;

create or replace function public.bar_me() returns table(bar_id uuid, role text)
language sql stable security definer set search_path = public as $$
  select m.bar_id, m.role from bar_members m where m.user_id = auth.uid()
$$;

create or replace function public.bar_create(p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  perform pg_advisory_xact_lock(42);
  if exists(select 1 from bars) then raise exception 'bar already exists'; end if;
  insert into bars(name) values (coalesce(nullif(p_name,''),'My Bar')) returning id into v;
  insert into bar_members(bar_id,user_id,role,email) values (v, auth.uid(), 'admin', bar_my_email());
  insert into bar_audit(bar_id,user_id,email,action,after) values (v, auth.uid(), bar_my_email(), 'bar_create', jsonb_build_object('name', p_name));
  return v;
end $$;

create or replace function public.bar_members_list(p_bar uuid) returns table(user_id uuid, email text, role text)
language plpgsql stable security definer set search_path = public as $$
begin
  if bar_role(p_bar) is distinct from 'admin' then raise exception 'Only the admin login can do that.'; end if;
  return query select m.user_id, m.email, m.role from bar_members m where m.bar_id = p_bar order by m.role, m.email;
end $$;

create or replace function public.bar_add_member(p_bar uuid, p_user uuid, p_role text) returns void
language plpgsql security definer set search_path = public, auth as $$
declare em text;
begin
  if bar_role(p_bar) is distinct from 'admin' then raise exception 'Only the admin login can do that.'; end if;
  if p_role not in ('admin','viewer') then raise exception 'Unknown role'; end if;
  select email::text into em from auth.users where id = p_user;
  if em is null then raise exception 'That login does not exist.'; end if;
  if exists(select 1 from bar_members where user_id = p_user and bar_id <> p_bar) then raise exception 'That login belongs to another bar.'; end if;
  insert into bar_members(bar_id,user_id,role,email) values (p_bar,p_user,p_role,em)
    on conflict (bar_id,user_id) do update set role = excluded.role, email = excluded.email;
  insert into bar_audit(bar_id,user_id,email,action,after) values (p_bar, auth.uid(), bar_my_email(), 'login_add', jsonb_build_object('email',em,'role',p_role));
end $$;

create or replace function public.bar_remove_member(p_bar uuid, p_user uuid) returns void
language plpgsql security definer set search_path = public, auth as $$
declare em text;
begin
  if bar_role(p_bar) is distinct from 'admin' then raise exception 'Only the admin login can do that.'; end if;
  if p_user = auth.uid() then raise exception 'You cannot remove your own login.'; end if;
  delete from bar_members where bar_id = p_bar and user_id = p_user returning email into em;
  if em is null then raise exception 'That login is not part of this bar.'; end if;
  delete from auth.refresh_tokens where user_id = p_user::text;
  delete from auth.sessions where user_id = p_user;
  insert into bar_audit(bar_id,user_id,email,action,before) values (p_bar, auth.uid(), bar_my_email(), 'login_remove', jsonb_build_object('email',em));
end $$;

create or replace function public.bar_reset_password(p_bar uuid, p_user uuid, p_pass text) returns void
language plpgsql security definer set search_path = public, auth, extensions as $$
declare em text;
begin
  if bar_role(p_bar) is distinct from 'admin' then raise exception 'Only the admin login can do that.'; end if;
  if length(coalesce(p_pass,'')) < 8 then raise exception 'The password must be at least 8 characters.'; end if;
  select email into em from bar_members where bar_id = p_bar and user_id = p_user;
  if em is null then raise exception 'That login is not part of this bar.'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_pass, extensions.gen_salt('bf')), updated_at = now() where id = p_user;
  delete from auth.refresh_tokens where user_id = p_user::text;
  delete from auth.sessions where user_id = p_user;
  insert into bar_audit(bar_id,user_id,email,action,after) values (p_bar, auth.uid(), bar_my_email(), 'password_reset', jsonb_build_object('email',em));
end $$;

create or replace function public.bar_log_event(p_bar uuid, p_action text, p_info jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if bar_role(p_bar) is null then raise exception 'not a member'; end if;
  if p_action not in ('login','logout','password_change','email','print') then raise exception 'unknown event'; end if;
  insert into bar_audit(bar_id,user_id,email,action,after) values (p_bar, auth.uid(), bar_my_email(), p_action, p_info);
end $$;

create or replace function public.bar_log_backup(p_bar uuid, p_file text, p_bytes int) returns void
language plpgsql security definer set search_path = public as $$
begin
  if bar_role(p_bar) is null then raise exception 'not a member'; end if;
  insert into bar_audit(bar_id,user_id,email,action,after) values (p_bar, auth.uid(), bar_my_email(), 'backup', jsonb_build_object('file',p_file,'bytes',p_bytes));
end $$;


create or replace function public.bar_put_many(p_bar uuid, p_ops jsonb) returns text[]
language plpgsql security definer set search_path = public as $$
declare
  r text := bar_role(p_bar);
  me uuid := auth.uid();
  em text := bar_my_email();
  op jsonb; p text; d jsonb; dl numeric; del boolean;
  cur bar_docs%rowtype; found_ boolean; nd jsonb; act text;
  skipped text[] := '{}';
begin
  if me is null then raise exception 'not signed in'; end if;
  if r is null then raise exception 'This login no longer has access to the bar.'; end if;
  for op in select * from jsonb_array_elements(coalesce(p_ops,'[]'::jsonb)) loop
    p := op->>'path'; d := op->'data'; del := coalesce((op->>'del')::boolean, false);
    dl := case when op->'delta' is null or jsonb_typeof(op->'delta') = 'null' then null else (op->>'delta')::numeric end;
    if p is null or p = '' then continue; end if;
    select * into cur from bar_docs where bar_id = p_bar and path = p for update;
    found_ := found and not cur.deleted;

    -- what a viewer login may do: take orders and payments, nothing the admin manages
    if r = 'viewer' then
      if p = 'settings' or p like 'cust/%'
         or (p like 'item/%' and (del or not found_ or dl is null))
         or (p like 'bill/%' and (del or (found_ and d is distinct from cur.data))) then
        skipped := skipped || p;
        insert into bar_audit(bar_id,user_id,email,action,path,before,after) values (p_bar, me, em, 'refused', p, case when found_ then cur.data end, d);
        continue;
      end if;
      if p like 'item/%' then
        -- a sale: only the stock count changes, everything else stays as the admin set it
        if dl <> 0 then
          nd := jsonb_set(cur.data, '{stock}', to_jsonb(coalesce((cur.data->>'stock')::numeric,0) + dl));
          update bar_docs set data = nd, updated_at = now(), updated_by = me where bar_id = p_bar and path = p;
          insert into bar_audit(bar_id,user_id,email,action,path,before,after) values (p_bar, me, em, 'stock', p, cur.data, nd);
        end if;
        if (d - 'stock') is distinct from (cur.data - 'stock') then
          skipped := skipped || p;
          insert into bar_audit(bar_id,user_id,email,action,path,before,after) values (p_bar, me, em, 'refused', p, cur.data, d);
        end if;
        continue;
      end if;
    end if;

    if del then
      if found_ then
        update bar_docs set deleted = true, updated_at = now(), updated_by = me where bar_id = p_bar and path = p;
        insert into bar_audit(bar_id,user_id,email,action,path,before) values (p_bar, me, em, 'delete', p, cur.data);
      end if;
      continue;
    end if;

    nd := d;
    if p like 'item/%' and found_ and dl is not null then
      nd := jsonb_set(d, '{stock}', to_jsonb(coalesce((cur.data->>'stock')::numeric,0) + dl));
    end if;
    if found_ and nd = cur.data then continue; end if;

    act := case when not found_ then 'create'
                when p like 'item/%' and (nd - 'stock') = (cur.data - 'stock') then 'stock'
                else 'update' end;
    insert into bar_docs(bar_id,path,data,deleted,updated_at,updated_by) values (p_bar,p,nd,false,now(),me)
      on conflict (bar_id,path) do update set data = excluded.data, deleted = false, updated_at = now(), updated_by = me;
    insert into bar_audit(bar_id,user_id,email,action,path,before,after) values (p_bar, me, em, act, p, case when found_ then cur.data end, nd);
  end loop;
  return skipped;
end $$;

create or replace function public.bar_report(p_bar uuid, p_from text, p_to text, p_group text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare res jsonb;
begin
  if bar_role(p_bar) is null then raise exception 'not a member'; end if;
  with b as (
    select split_part(path,'/',2) as day, data as v from bar_docs
    where bar_id = p_bar and not deleted and path like 'bill/%'
      and split_part(path,'/',2) between p_from and p_to
  ), bk as (
    select case when p_group = 'month' then left(day,7) else day end as k, v,
           coalesce((v->>'void')::boolean,false) as vd from b
  ), ln as (
    select bk.k, l from bk, jsonb_array_elements(coalesce(bk.v->'lines','[]'::jsonb)) l where not bk.vd
  ), lsum as (
    select k,
      sum(((l->>'price')::numeric - coalesce((l->>'cost')::numeric,0)) * (l->>'qty')::numeric) as pr,
      sum(coalesce((l->>'cost')::numeric,0) * (l->>'qty')::numeric) as cogs,
      sum((l->>'qty')::numeric) as units
    from ln group by k
  ), bsum as (
    select k,
      sum(case when vd then 0 else (v->>'total')::numeric end) as sales,
      sum(case when vd then 0 else coalesce((v->>'sub')::numeric,0) end) as net,
      count(*) filter (where not vd) as bills,
      count(*) filter (where vd) as voids,
      sum(case when vd then 0 else coalesce((v->>'disc')::numeric,0) end) as disc
    from bk group by k
  ), pays as (
    select k, v->>'pay' as pay, sum((v->>'total')::numeric) as amt from bk where not vd group by k, v->>'pay'
  ), rp as (
    select case when p_group = 'month' then left(split_part(path,'/',2),7) else split_part(path,'/',2) end as k,
           data->>'pay' as pay, sum((data->>'amt')::numeric) as amt
    from bar_docs where bar_id = p_bar and not deleted and path like 'repay/%'
      and split_part(path,'/',2) between p_from and p_to
    group by 1, 2
  ), keys as (select k from bsum union select k from rp
  ), rows_ as (
    select keys.k,
      jsonb_build_object('k', keys.k, 'sales', coalesce(bs.sales,0), 'net', coalesce(bs.net,0), 'bills', coalesce(bs.bills,0),
        'voids', coalesce(bs.voids,0), 'cash', 0, 'card', 0, 'ewallet', 0,
        'profit', coalesce(ls.pr,0) - coalesce(bs.disc,0), 'cogs', coalesce(ls.cogs,0), 'units', coalesce(ls.units,0),
        'disc', coalesce(bs.disc,0))
      || coalesce((select jsonb_object_agg(pay, amt) from pays where pays.k = keys.k and pay is not null), '{}')
      || coalesce((select jsonb_object_agg('rep_' || pay, amt) || jsonb_build_object('rep', sum(amt)) from rp where rp.k = keys.k), '{}') as j
    from keys left join bsum bs on bs.k = keys.k left join lsum ls on ls.k = keys.k
  ), items as (
    select l->>'name' as name, sum((l->>'qty')::numeric) as qty,
      sum((l->>'price')::numeric * (l->>'qty')::numeric - coalesce((l->>'dsc')::numeric,0)) as amt,
      sum(((l->>'price')::numeric - coalesce((l->>'cost')::numeric,0)) * (l->>'qty')::numeric - coalesce((l->>'dsc')::numeric,0)) as profit
    from ln group by 1 order by amt desc limit 15
  )
  select jsonb_build_object(
    'rows', coalesce((select jsonb_agg(j order by k) from rows_), '[]'),
    'items', coalesce((select jsonb_agg(jsonb_build_object('name',name,'qty',qty,'amt',amt,'profit',profit) order by amt desc) from items), '[]'))
  into res;
  return res;
end $$;

create or replace function public.bar_cust_key(v jsonb) returns text language sql immutable as $$
  select case when coalesce(v->>'cid','') <> '' then 'id:' || (v->>'cid')
    else 'n:' || lower(regexp_replace(btrim(coalesce(v->>'tab','')), '\s+', ' ', 'g')) end
$$;

create or replace function public.bar_customers(p_bar uuid, p_from text, p_to text)
returns table(key text, cid text, name text, bills bigint, visits bigint, spent numeric, avg numeric, last text, fav jsonb)
language plpgsql stable security definer set search_path = public as $$
begin
  if bar_role(p_bar) is null then raise exception 'not a member'; end if;
  return query
  with b as (
    select split_part(d.path,'/',2) as day, d.data as v, bar_cust_key(d.data) as ck
    from bar_docs d where d.bar_id = p_bar and not d.deleted and d.path like 'bill/%'
      and split_part(d.path,'/',2) between p_from and p_to and not coalesce((d.data->>'void')::boolean,false)
  ), agg as (
    select ck, count(*) as n, count(distinct day) as vis, sum((v->>'total')::numeric) as sp, max(day) as lst,
      (array_agg(v->>'tab' order by (v->>'t')::numeric desc))[1] as nm,
      (array_agg(nullif(v->>'cid','')) filter (where nullif(v->>'cid','') is not null))[1] as c
    from b group by ck
  ), fv as (
    select ck, jsonb_agg(jsonb_build_object('name', nm, 'qty', q) order by q desc) as f from (
      select ck, nm, q, row_number() over (partition by ck order by q desc) rn from (
        select b.ck, l->>'name' nm, sum((l->>'qty')::numeric) q from b, jsonb_array_elements(coalesce(b.v->'lines','[]')) l group by 1, 2) x) y
    where rn <= 3 group by ck
  )
  select agg.ck, agg.c, agg.nm, agg.n, agg.vis, agg.sp, round(agg.sp / agg.n), agg.lst, coalesce(fv.f, '[]')
  from agg left join fv on fv.ck = agg.ck order by agg.sp desc;
end $$;

create or replace function public.bar_customer_bills(p_bar uuid, p_from text, p_to text, p_key text) returns setof jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if bar_role(p_bar) is null then raise exception 'not a member'; end if;
  return query
  select d.data || jsonb_build_object('day', split_part(d.path,'/',2))
  from bar_docs d where d.bar_id = p_bar and not d.deleted and d.path like 'bill/%'
    and split_part(d.path,'/',2) between p_from and p_to
    and not coalesce((d.data->>'void')::boolean,false) and bar_cust_key(d.data) = p_key
  order by (d.data->>'t')::numeric desc;
end $$;

revoke all on function public.bar_put_many(uuid,jsonb), public.bar_create(text), public.bar_members_list(uuid),
  public.bar_add_member(uuid,uuid,text), public.bar_remove_member(uuid,uuid), public.bar_reset_password(uuid,uuid,text),
  public.bar_log_event(uuid,text,jsonb), public.bar_log_backup(uuid,text,int), public.bar_report(uuid,text,text,text),
  public.bar_customers(uuid,text,text), public.bar_customer_bills(uuid,text,text,text), public.bar_me() from public, anon;
grant execute on function public.bar_put_many(uuid,jsonb), public.bar_create(text), public.bar_members_list(uuid),
  public.bar_add_member(uuid,uuid,text), public.bar_remove_member(uuid,uuid), public.bar_reset_password(uuid,uuid,text),
  public.bar_log_event(uuid,text,jsonb), public.bar_log_backup(uuid,text,int), public.bar_report(uuid,text,text,text),
  public.bar_customers(uuid,text,text), public.bar_customer_bills(uuid,text,text,text), public.bar_me() to authenticated;
grant execute on function public.bar_exists() to anon, authenticated;

insert into storage.buckets (id, name, public) values ('backups', 'backups', false) on conflict (id) do nothing;
drop policy if exists backups_add on storage.objects;
create policy backups_add on storage.objects for insert to authenticated
  with check (bucket_id = 'backups' and public.bar_role(((storage.foldername(name))[1])::uuid) is not null);
drop policy if exists backups_read on storage.objects;
create policy backups_read on storage.objects for select to authenticated
  using (bucket_id = 'backups' and public.bar_role(((storage.foldername(name))[1])::uuid) is not null);
