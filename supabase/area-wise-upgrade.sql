-- AREA-WISE UPGRADE for the existing Zone Target project.
-- Run this once in Supabase SQL Editor AFTER the original schema.sql has succeeded.
create table if not exists public.areas (
 id uuid primary key default gen_random_uuid(),
 name text not null,
 zone text not null,
 active boolean not null default true,
 created_at timestamptz not null default now(),
 unique (zone, name)
);
alter table public.demand_submissions add column if not exists area_id uuid references public.areas(id);
alter table public.demand_reservations add column if not exists area_id uuid references public.areas(id);

-- One finalized submission per area per month (not one per zone).
alter table public.demand_submissions drop constraint if exists demand_submissions_month_key_zone_key;
create unique index if not exists demand_submissions_month_area_uidx
 on public.demand_submissions(month_key, area_id) where area_id is not null;
create index if not exists areas_zone_active_idx on public.areas(zone, active);

alter table public.areas enable row level security;
drop policy if exists areas_read_assigned on public.areas;
create policy areas_read_assigned on public.areas for select to authenticated
 using (public.is_admin() or (active=true and exists(
   select 1 from public.profiles p where p.id=auth.uid() and p.active=true and p.role='zonal_head' and p.zone=areas.zone
 )));
drop policy if exists areas_admin_insert on public.areas;
create policy areas_admin_insert on public.areas for insert to authenticated
 with check (public.is_admin());
drop policy if exists areas_admin_update on public.areas;
create policy areas_admin_update on public.areas for update to authenticated
 using (public.is_admin()) with check (public.is_admin());

drop policy if exists submissions_read on public.demand_submissions;
create policy submissions_read on public.demand_submissions for select to authenticated
 using (public.is_admin() or user_id=auth.uid());
drop policy if exists reservations_read on public.demand_reservations;
create policy reservations_read on public.demand_reservations for select to authenticated
 using (public.is_admin() or user_id=auth.uid());

create or replace function public.finalize_zone_target(p_month text,p_area_id uuid,p_items jsonb) returns jsonb
language plpgsql security definer set search_path=public as $$
declare prof public.profiles%rowtype; ar public.areas%rowtype; item jsonb; pid text; val numeric; pname text; avail numeric; n int:=0; total numeric:=0; sub_id uuid;
begin
 select * into prof from public.profiles where id=auth.uid() and active=true;
 if not found then raise exception 'Active profile required'; end if;
 if prof.role<>'zonal_head' or nullif(prof.zone,'') is null then raise exception 'Only an assigned Zonal Head can submit a target'; end if;
 select * into ar from public.areas where id=p_area_id and active=true;
 if not found then raise exception 'Selected area is not active'; end if;
 if ar.zone<>prof.zone then raise exception 'This area is not assigned to your zone'; end if;
 if p_month !~ '^[0-9]{4}-[0-9]{2}$' then raise exception 'Invalid target month'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'No target rows submitted'; end if;
 insert into public.demand_submissions(month_key,zone,area_id,user_id,total_value,line_count)
 values(p_month,prof.zone,p_area_id,prof.id,1,1) returning id into sub_id;
 for item in select value from jsonb_array_elements(p_items) order by value->>'product_id' loop
  pid:=btrim(item->>'product_id'); val:=(item->>'demand_value')::numeric; pname:=coalesce(nullif(item->>'product_name',''),pid);
  if pid is null or pid='' or val is null or val<=0 then raise exception 'Invalid product target row'; end if;
  select stock_value-reserved_value into avail from public.product_stock where product_id=pid for update;
  if not found then raise exception 'Unknown Product ID %',pid; end if;
  if val>avail then raise exception 'Insufficient stock for Product ID %. Available: %',pid,avail; end if;
  update public.product_stock set reserved_value=reserved_value+val,updated_at=now() where product_id=pid;
  insert into public.demand_reservations(submission_id,month_key,zone,area_id,product_id,product_name,demand_value,user_id)
  values(sub_id,p_month,prof.zone,p_area_id,pid,pname,val,prof.id);
  n:=n+1; total:=total+val;
 end loop;
 update public.demand_submissions set total_value=total,line_count=n where id=sub_id;
 return jsonb_build_object('submission_id',sub_id,'zone',prof.zone,'area',ar.name,'month',p_month,'total_value',total,'line_count',n,'status','finalized');
end $$;
revoke all on function public.finalize_zone_target(text,uuid,jsonb) from public,anon;
grant execute on function public.finalize_zone_target(text,uuid,jsonb) to authenticated;

-- Existing stock import function remains unchanged.
-- Admin can add/manage areas from the website's Manage Areas panel.
