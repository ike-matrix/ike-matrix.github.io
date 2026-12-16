-- Ike: one row per task (replaces the single JSON blob in matrix_state).
-- Additive only: matrix_state is left untouched as a backup.

create table public.tasks (
  user_id           uuid        not null default auth.uid() references auth.users on delete cascade,
  id                text        not null,                 -- client-generated id, e.g. "t_40inukd"
  title             text        not null default '',
  notes             text        not null default '',
  urgent            boolean,                              -- null = unsorted
  important         boolean,
  starred           boolean     not null default false,
  deadline          date,
  tag               text,
  parent_id         text,
  sort_order        integer     not null default 0,
  created_at        timestamptz,
  updated_at        timestamptz,                          -- client edit time
  completed_at      timestamptz,
  deleted_at        timestamptz,                          -- soft delete, so other devices learn about it
  rev               bigint      not null default 1,       -- bumped on every write; used for compare-and-swap
  server_updated_at timestamptz not null default clock_timestamp(),  -- pull cursor
  primary key (user_id, id)
);
create index tasks_user_server_updated on public.tasks (user_id, server_updated_at);
create index tasks_user_deadline on public.tasks (user_id, deadline) where deleted_at is null;

create table public.tags (
  user_id uuid not null default auth.uid() references auth.users on delete cascade,
  name    text not null,
  color   text not null default 'clay',
  primary key (user_id, name)
);

alter table public.tasks enable row level security;
alter table public.tags  enable row level security;

create policy "own tasks" on public.tasks for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy "own tags" on public.tags for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- rev + server timestamp are server-owned
create function public.tasks_stamp() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'UPDATE' then new.rev := old.rev + 1; else new.rev := 1; end if;
  new.server_updated_at := clock_timestamp();
  return new;
end $$;
create trigger tasks_stamp before insert or update on public.tasks
  for each row execute function public.tasks_stamp();

-- Push a batch of task changes atomically with per-row compare-and-swap.
-- p_tasks: [{id, expected_rev (null for new), deleted, title, notes, urgent, important,
--            starred, deadline, tag, parent_id, sort_order, created_at, updated_at, completed_at}]
-- p_tags:  full tag list [{name, color}] to replace the user's tags, or null to leave them.
-- If any row's current rev differs from expected_rev nothing is written and
-- {ok:false, conflicts:[ids]} is returned; the client then pulls and re-merges.
create function public.push_changes(p_tasks jsonb, p_tags jsonb default null)
returns jsonb
language plpgsql security invoker set search_path = '' as $$
declare
  uid uuid := auth.uid();
  bad text[];
  result jsonb;
begin
  if uid is null then raise exception 'not signed in'; end if;

  -- lock the rows we're about to touch, then compare revs
  perform 1 from public.tasks t
    where t.user_id = uid and t.id in (select x->>'id' from jsonb_array_elements(coalesce(p_tasks, '[]')) x)
    for update;
  select array_agg(x->>'id') into bad
    from jsonb_array_elements(coalesce(p_tasks, '[]')) x
    left join public.tasks t on t.user_id = uid and t.id = x->>'id'
    where t.rev is distinct from (x->>'expected_rev')::bigint;
  if bad is not null then
    return jsonb_build_object('ok', false, 'conflicts', to_jsonb(bad));
  end if;

  with src as (
    select * from jsonb_to_recordset(coalesce(p_tasks, '[]')) as r(
      id text, deleted boolean, title text, notes text, urgent boolean, important boolean,
      starred boolean, deadline date, tag text, parent_id text, sort_order integer,
      created_at timestamptz, updated_at timestamptz, completed_at timestamptz)
  ), up as (
    insert into public.tasks as t (user_id, id, title, notes, urgent, important, starred, deadline,
                                   tag, parent_id, sort_order, created_at, updated_at, completed_at, deleted_at)
    select uid, id, coalesce(title, ''), coalesce(notes, ''), urgent, important, coalesce(starred, false),
           deadline, tag, parent_id, coalesce(sort_order, 0), created_at, updated_at, completed_at,
           case when deleted then clock_timestamp() end
    from src
    on conflict (user_id, id) do update set
      title = excluded.title, notes = excluded.notes, urgent = excluded.urgent,
      important = excluded.important, starred = excluded.starred, deadline = excluded.deadline,
      tag = excluded.tag, parent_id = excluded.parent_id, sort_order = excluded.sort_order,
      created_at = excluded.created_at, updated_at = excluded.updated_at,
      completed_at = excluded.completed_at,
      deleted_at = case when excluded.deleted_at is null then null else coalesce(t.deleted_at, excluded.deleted_at) end
    returning t.id, t.rev, t.deleted_at is not null as deleted
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'rev', rev, 'deleted', deleted)), '[]') into result from up;

  if p_tags is not null then
    delete from public.tags g where g.user_id = uid
      and g.name not in (select x->>'name' from jsonb_array_elements(p_tags) x);
    insert into public.tags (user_id, name, color)
      select uid, x->>'name', coalesce(x->>'color', 'clay') from jsonb_array_elements(p_tags) x
      where coalesce(x->>'name', '') <> ''
      on conflict (user_id, name) do update set color = excluded.color;
  end if;

  return jsonb_build_object('ok', true, 'rows', result);
end $$;

revoke execute on function public.push_changes(jsonb, jsonb) from public, anon;
grant execute on function public.push_changes(jsonb, jsonb) to authenticated;
revoke execute on function public.tasks_stamp() from public, anon, authenticated;

-- signed-in users may read/write their own rows (RLS above scopes them); no hard deletes of tasks
grant select, insert, update on public.tasks to authenticated;
grant select, insert, update, delete on public.tags to authenticated;
grant usage on schema public to authenticated;
