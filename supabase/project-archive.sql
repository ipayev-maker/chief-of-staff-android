-- Archive is independent of business status; restoration preserves obligations.
alter table public.projects add column if not exists archived_at timestamptz;
alter table public.commitments add column if not exists archived_at timestamptz;
alter table public.commitments add column if not exists archive_project_id uuid references public.projects(id);
alter table public.meetings add column if not exists archived_at timestamptz;
alter table public.meetings add column if not exists archive_project_id uuid references public.projects(id);

create or replace function public.cos_set_archive(p_kind text,p_id uuid,p_archived boolean)
returns jsonb language plpgsql security invoker
set search_path=pg_catalog,public,pg_temp as $$
declare stamp timestamptz:=clock_timestamp(); parent_id uuid; changed integer;
begin
 perform public.cos_inbox_require_service();
 if p_kind is null or p_kind not in ('project','task') or p_id is null or p_archived is null then
  raise exception using errcode='22023',message='invalid_archive_request';
 end if;
 if p_kind='project' then
  perform 1 from public.projects where id=p_id for update;
  if not found then raise exception using errcode='P0002',message='project_not_found'; end if;
  if p_archived then
   if exists(select 1 from public.time_entries e join public.commitments c on c.id=e.commitment_id where c.project_id=p_id and e.ended_at is null and e.source='timer') then
    raise exception using errcode='55000',message='stop_timer_before_archive';
   end if;
   update public.projects set archived_at=stamp where id=p_id and archived_at is null;
   update public.commitments set archived_at=stamp,archive_project_id=p_id where project_id=p_id and archived_at is null and deleted_at is null;
   update public.meetings set archived_at=stamp,archive_project_id=p_id where project_id=p_id and archived_at is null;
  else
   update public.projects set archived_at=null where id=p_id;
   update public.commitments set archived_at=null,archive_project_id=null where archive_project_id=p_id;
   update public.meetings set archived_at=null,archive_project_id=null where archive_project_id=p_id;
  end if;
 else
  select project_id into parent_id from public.commitments where id=p_id and deleted_at is null;
  if not found then raise exception using errcode='P0002',message='task_not_found'; end if;
  -- Same lock order as project archive avoids restore/archive races.
  if parent_id is not null then perform 1 from public.projects where id=parent_id for update; end if;
  perform 1 from public.commitments where id=p_id for update;
  if not p_archived and exists(select 1 from public.projects where id=parent_id and archived_at is not null) then
   raise exception using errcode='55000',message='restore_project_first';
  end if;
  if p_archived and exists(select 1 from public.time_entries where commitment_id=p_id and ended_at is null and source='timer') then
   raise exception using errcode='55000',message='stop_timer_before_archive';
  end if;
  update public.commitments set archived_at=case when p_archived then coalesce(archived_at,stamp) else null end,
   archive_project_id=case when p_archived then archive_project_id else null end where id=p_id;
 end if;
 return jsonb_build_object('ok',true,'kind',p_kind,'id',p_id,'archived',p_archived);
end $$;
revoke all on function public.cos_set_archive(text,uuid,boolean) from public,anon,authenticated;
grant execute on function public.cos_set_archive(text,uuid,boolean) to service_role;

-- Stale inbox proposals cannot modify an archived task or add work to an archive.
create or replace function public.cos_guard_archive() returns trigger
language plpgsql security invoker set search_path=pg_catalog,public,pg_temp as $$
begin
 if TG_OP='UPDATE' and old.archived_at is not null and
  (to_jsonb(new)-array['archived_at','archive_project_id','updated_at','cos_version']) is distinct from
  (to_jsonb(old)-array['archived_at','archive_project_id','updated_at','cos_version']) then
  raise exception using errcode='55000',message='restore_before_edit';
 end if;
 if new.archived_at is null and new.project_id is not null then
  perform 1 from public.projects where id=new.project_id for share;
  if exists(select 1 from public.projects where id=new.project_id and archived_at is not null) then
   raise exception using errcode='55000',message='restore_project_first';
  end if;
 end if;
 return new;
end $$;
revoke all on function public.cos_guard_archive() from public,anon,authenticated;
create trigger cos_guard_task_archive before insert or update on public.commitments for each row execute function public.cos_guard_archive();
create trigger cos_guard_meeting_archive before insert or update on public.meetings for each row execute function public.cos_guard_archive();
notify pgrst,'reload schema';

-- Keep legacy digest signatures/ACLs while removing archive rows from summaries.
do $$
declare f record; definition text;
begin
 for f in select oid,proname from pg_proc where pronamespace='public'::regnamespace and proname in ('get_daily_digest','get_morning_digest','recalculate_project_risk') loop
  definition:=pg_get_functiondef(f.oid);
  if f.proname='recalculate_project_risk' then
   definition:=replace(definition,'WHERE project_id = p_project_id AND status', 'WHERE archived_at is null AND deleted_at is null AND project_id = p_project_id AND status');
   definition:=replace(definition,'WHERE b.project_id', 'WHERE b.archived_at is null AND a.archived_at is null AND b.deleted_at is null AND a.deleted_at is null AND b.project_id');
  else
   definition:=regexp_replace(definition,'where c.status', 'where c.archived_at is null and c.deleted_at is null and c.status','gi');
   definition:=regexp_replace(definition,'where p.status', 'where p.archived_at is null and p.status','gi');
   definition:=regexp_replace(definition,'where p.risk_level', 'where p.archived_at is null and p.risk_level','gi');
   definition:=replace(definition,'FROM projects WHERE status', 'FROM projects WHERE archived_at is null AND status');
  end if;
  execute definition;
 end loop;
end $$;
