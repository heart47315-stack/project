alter table public.health_tasks
  add column if not exists series_id uuid,
  add column if not exists deleted_at timestamptz;

update public.health_tasks
set series_id = gen_random_uuid()
where series_id is null;

alter table public.health_tasks
  alter column series_id set default gen_random_uuid(),
  alter column series_id drop not null;

with duplicate_occurrences as (
  select
    id,
    row_number() over (
      partition by series_id, task_date, task_time
      order by id
    ) as occurrence_number
  from public.health_tasks
)
update public.health_tasks as tasks
set series_id = gen_random_uuid()
from duplicate_occurrences
where tasks.id = duplicate_occurrences.id
  and duplicate_occurrences.occurrence_number > 1;

create index if not exists health_tasks_series_idx
  on public.health_tasks (user_id, series_id, task_date);

create unique index if not exists health_tasks_series_occurrence_idx
  on public.health_tasks (series_id, task_date, task_time);

alter table public.health_task_history
  add column if not exists event_type text,
  add column if not exists before_data jsonb,
  add column if not exists after_data jsonb;

update public.health_task_history
set event_type = case
  when action in ('created', 'updated', 'status_changed', 'deleted') then action
  when old_status is distinct from new_status then 'status_changed'
  else 'updated'
end
where event_type is null;

alter table public.health_task_history
  alter column event_type set not null;

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'public.health_task_history'::regclass
      and conname = 'health_task_history_event_type_check'
  ) then
    alter table public.health_task_history
      add constraint health_task_history_event_type_check
      check (event_type in ('created', 'updated', 'status_changed', 'deleted'));
  end if;
end;
$$;

update public.health_task_history as history
set user_id = tasks.user_id
from public.health_tasks as tasks
where history.user_id is null
  and history.task_id = tasks.id;

alter table public.health_task_history
  alter column user_id set not null,
  alter column task_id drop not null;

alter table public.health_task_history
  drop constraint if exists health_task_history_task_id_fkey;

alter table public.health_task_history
  add constraint health_task_history_task_id_fkey
  foreign key (task_id)
  references public.health_tasks(id)
  on delete set null;

alter table public.health_tasks enable row level security;
alter table public.health_task_history enable row level security;

drop policy if exists "Users can view own health tasks" on public.health_tasks;
drop policy if exists "Users can select own health tasks" on public.health_tasks;
drop policy if exists "Users can insert own health tasks" on public.health_tasks;
drop policy if exists "Users can update own health tasks" on public.health_tasks;
drop policy if exists "Users can delete own health tasks" on public.health_tasks;

create policy "Users can select own health tasks"
  on public.health_tasks
  for select
  to authenticated
  using (auth.uid() = user_id);

create policy "Users can insert own health tasks"
  on public.health_tasks
  for insert
  to authenticated
  with check (auth.uid() = user_id and deleted_at is null);

create policy "Users can update own health tasks"
  on public.health_tasks
  for update
  to authenticated
  using (auth.uid() = user_id and deleted_at is null)
  with check (auth.uid() = user_id);

drop policy if exists "users manage own history" on public.health_task_history;
drop policy if exists "Users can read own health task history" on public.health_task_history;

create policy "Users can read own health task history"
  on public.health_task_history
  for select
  to authenticated
  using (auth.uid() = user_id);

revoke all on table public.health_tasks from public, anon, authenticated;
grant select, insert, update on table public.health_tasks to authenticated;

revoke all on table public.health_task_history from public, anon, authenticated;
grant select on table public.health_task_history to authenticated;

create index if not exists health_task_history_user_occurred_idx
  on public.health_task_history (user_id, occurred_at desc);

create index if not exists health_task_history_task_idx
  on public.health_task_history (task_id, occurred_at desc);

insert into public.health_task_history (
  user_id,
  task_id,
  event_type,
  after_data,
  occurred_at
)
select
  tasks.user_id,
  tasks.id,
  'created',
  to_jsonb(tasks),
  tasks.created_at
from public.health_tasks as tasks
where not exists (
  select 1
  from public.health_task_history as history
  where history.task_id = tasks.id
    and history.event_type = 'created'
);

create or replace function public.medsafeai_audit_health_task()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  before_snapshot jsonb;
  after_snapshot jsonb;
  event_name text;
begin
  if tg_op = 'INSERT' then
    insert into public.health_task_history (user_id, task_id, event_type, after_data)
    values (new.user_id, new.id, 'created', to_jsonb(new));
    return new;
  end if;

  if tg_op = 'UPDATE' then
    if (to_jsonb(new) - array['updated_at', 'notification_id'])
      is not distinct from
      (to_jsonb(old) - array['updated_at', 'notification_id']) then
      return new;
    end if;

    before_snapshot := to_jsonb(old);
    after_snapshot := to_jsonb(new);

    if old.deleted_at is null and new.deleted_at is not null then
      event_name := 'deleted';
    elsif old.status is distinct from new.status then
      event_name := 'status_changed';
    else
      event_name := 'updated';
    end if;

    insert into public.health_task_history (user_id, task_id, event_type, before_data, after_data)
    values (new.user_id, new.id, event_name, before_snapshot, after_snapshot);
    return new;
  end if;

  insert into public.health_task_history (user_id, task_id, event_type, before_data)
  values (old.user_id, old.id, 'deleted', to_jsonb(old));
  return old;
end;
$$;

revoke all on function public.medsafeai_audit_health_task() from public, anon, authenticated;

drop trigger if exists medsafeai_health_task_audit on public.health_tasks;
create trigger medsafeai_health_task_audit
  after insert or update or delete on public.health_tasks
  for each row execute function public.medsafeai_audit_health_task();

notify pgrst, 'reload schema';
