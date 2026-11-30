-- Monthly Zone Target System. Run in Supabase SQL Editor on a fresh project.
create extension if not exists pgcrypto;
create table if not exists public.profiles (
 id uuid primary key references auth.users(id) on delete cascade,
 display_name text not null default '', zone text,
 role text not null default 'zonal_head' check(role in ('admin','zonal_head')),
 active boolean not null default false, created_at timestamptz not null default now()
);
create table if not exists public.product_stock (
 product_id text primary key,
 stock_value numeric(14,2) not null default 0 check(stock_value>=0),
 reserved_value numeric(14,2) not null default 0 check(reserved_value>=0 and reserved_value<=stock_value),
 updated_at timestamptz not null default now()
);
-- One final submission per zone per calendar month.
create table if not exists public.demand_submissions (
 id uuid primary key default gen_random_uuid(), month_key text not null check(month_key ~ '^[0-9]{4}-[0-9]{2}$'),
 zone text not null, user_id uuid not null references public.profiles(id),
 total_value numeric(14,2) not null check(total_value>0), line_count integer not null check(line_count>0),
 created_at timestamptz not null default now(), unique(month_key,zone)
);
create table if not exists public.demand_reservations (
 id uuid primary key default gen_random_uuid(), submission_id uuid not null references public.demand_submissions(id) on delete restrict,
 month_key text not null, zone text not null, product_id text not null references public.product_stock(product_id),
 product_name text not null, demand_value numeric(14,2) not null check(demand_value>0),
 user_id uuid not null references public.profiles(id), created_at timestamptz not null default now()
);
create index if not exists demand_reservations_month_zone_idx on public.demand_reservations(month_key,zone,created_at desc);
create index if not exists demand_submissions_month_idx on public.demand_submissions(month_key,created_at desc);
alter table public.profiles enable row level security;
alter table public.product_stock enable row level security;
alter table public.demand_submissions enable row level security;
alter table public.demand_reservations enable row level security;
create or replace function public.is_admin() returns boolean language sql stable security definer set search_path=public as $$ select exists(select 1 from profiles where id=auth.uid() and role='admin' and active=true) $$;
drop policy if exists profile_read_self on public.profiles;
create policy profile_read_self on public.profiles for select to authenticated using(id=auth.uid() or public.is_admin());
drop policy if exists stock_read_auth on public.product_stock;
create policy stock_read_auth on public.product_stock for select to authenticated using(true);
drop policy if exists submissions_read on public.demand_submissions;
create policy submissions_read on public.demand_submissions for select to authenticated using(public.is_admin() or user_id=auth.uid());
drop policy if exists reservations_read on public.demand_reservations;
create policy reservations_read on public.demand_reservations for select to authenticated using(public.is_admin() or user_id=auth.uid());

-- Admin stock import is a REPLACE snapshot. Reserved target amounts are never reset.
create or replace function public.admin_import_stock(p_month text,p_rows jsonb) returns jsonb
language plpgsql security definer set search_path=public as $$
declare r jsonb; n int:=0; pid text; val numeric; bad_pid text; incoming_ids text[]; month_reserved numeric;
begin
 if not public.is_admin() then raise exception 'Admin access required'; end if;
 if p_month !~ '^[0-9]{4}-[0-9]{2}$' then raise exception 'Invalid stock month'; end if;
 if jsonb_typeof(p_rows)<>'array' or jsonb_array_length(p_rows)=0 then raise exception 'Rows must be a non-empty JSON array'; end if;
 if exists(select 1 from jsonb_array_elements(p_rows) x where nullif(btrim(x->>'product_id'),'') is null or coalesce((x->>'stock_value')::numeric,-1)<0) then raise exception 'Invalid Product ID or Stock Value'; end if;
 if (select count(*) from jsonb_array_elements(p_rows))<>(select count(distinct btrim(x->>'product_id')) from jsonb_array_elements(p_rows) x) then raise exception 'Duplicate Product ID found'; end if;
 select array_agg(btrim(x->>'product_id')) into incoming_ids from jsonb_array_elements(p_rows) x;
 -- Preserve reservations only for the month being imported; previous months remain in history but do not consume this month's stock.
 select ps.product_id into bad_pid
 from jsonb_array_elements(p_rows) x
 join product_stock ps on ps.product_id=btrim(x->>'product_id')
 cross join lateral (select coalesce(sum(dr.demand_value),0) as reserved from demand_reservations dr where dr.month_key=p_month and dr.product_id=ps.product_id) mr
 where (x->>'stock_value')::numeric < mr.reserved limit 1;
 if bad_pid is not null then raise exception 'Replace cancelled: stock is below this month confirmed target for Product ID %',bad_pid; end if;
 -- Omitted catalogue products become zero available for this month, except for targets already finalized this month.
 update product_stock ps set
  reserved_value=coalesce((select sum(dr.demand_value) from demand_reservations dr where dr.month_key=p_month and dr.product_id=ps.product_id),0),
  stock_value=coalesce((select sum(dr.demand_value) from demand_reservations dr where dr.month_key=p_month and dr.product_id=ps.product_id),0),
  updated_at=now()
 where not(ps.product_id=any(incoming_ids));
 for r in select value from jsonb_array_elements(p_rows) loop
  pid:=btrim(r->>'product_id'); val:=(r->>'stock_value')::numeric;
  select coalesce(sum(dr.demand_value),0) into month_reserved from demand_reservations dr where dr.month_key=p_month and dr.product_id=pid;
  insert into product_stock(product_id,stock_value,reserved_value,updated_at) values(pid,val,month_reserved,now())
  on conflict(product_id) do update set stock_value=excluded.stock_value,reserved_value=excluded.reserved_value,updated_at=now(); n:=n+1;
 end loop;
 return jsonb_build_object('replaced_products',n,'mode','replace','month',p_month,'current_month_reservations_preserved',true);
end $$;
-- Called only after the Zonal Head reviews the second-page confirmation.
-- The transaction either reserves every product and records one submission, or does nothing.
create or replace function public.finalize_zone_target(p_month text,p_items jsonb) returns jsonb
language plpgsql security definer set search_path=public as $$
declare prof profiles%rowtype; item jsonb; pid text; val numeric; pname text; avail numeric; n int:=0; total numeric:=0; sub_id uuid;
begin
 select * into prof from profiles where id=auth.uid() and active=true;
 if not found then raise exception 'Active profile required'; end if;
 if prof.role<>'zonal_head' or nullif(prof.zone,'') is null then raise exception 'Only an assigned Zonal Head can submit a zone target'; end if;
 if p_month !~ '^[0-9]{4}-[0-9]{2}$' then raise exception 'Invalid target month'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'No target rows submitted'; end if;
 -- Lock the month-zone submission slot first. Unique constraint also protects concurrent duplicate submissions.
 insert into demand_submissions(month_key,zone,user_id,total_value,line_count) values(p_month,prof.zone,prof.id,1,1) returning id into sub_id;
 -- Process in stable product order and lock each stock row. Any error rolls back the submission row too.
 for item in select value from jsonb_array_elements(p_items) order by value->>'product_id' loop
  pid:=btrim(item->>'product_id'); val:=(item->>'demand_value')::numeric; pname:=coalesce(nullif(item->>'product_name',''),pid);
  if pid is null or pid='' or val is null or val<=0 then raise exception 'Invalid product target row'; end if;
  select stock_value-reserved_value into avail from product_stock where product_id=pid for update;
  if not found then raise exception 'Unknown Product ID %',pid; end if;
  if val>avail then raise exception 'Insufficient stock for Product ID %. Available: %',pid,avail; end if;
  update product_stock set reserved_value=reserved_value+val,updated_at=now() where product_id=pid;
  insert into demand_reservations(submission_id,month_key,zone,product_id,product_name,demand_value,user_id) values(sub_id,p_month,prof.zone,pid,pname,val,prof.id);
  n:=n+1; total:=total+val;
 end loop;
 update demand_submissions set total_value=total,line_count=n where id=sub_id;
 return jsonb_build_object('submission_id',sub_id,'zone',prof.zone,'month',p_month,'total_value',total,'line_count',n,'status','finalized');
end $$;
revoke all on function public.admin_import_stock(text,jsonb) from public,anon,authenticated;
grant execute on function public.admin_import_stock(text,jsonb) to authenticated;
revoke all on function public.finalize_zone_target(text,jsonb) from public,anon;
grant execute on function public.finalize_zone_target(text,jsonb) to authenticated;

-- After creating accounts in Supabase Auth, set their profile records manually:
-- update public.profiles set role='admin', active=true, display_name='Admin' where id='<AUTH-USER-UUID>';
-- update public.profiles set role='zonal_head', zone='YOUR EXACT ZONE', active=true, display_name='Zone Head Name' where id='<AUTH-USER-UUID>';
