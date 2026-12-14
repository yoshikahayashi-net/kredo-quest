-- クレドクエスト：毎週水曜日ポイント2倍デー
-- これは個人作業用リポジトリの受け渡し候補です。本番DBへはまだ適用しないでください。
-- 本番反映前に会社側リポジトリと本番SQLの状態を確認し、実機テストを行ってください。

create table if not exists public.kredo_point_bonus_exceptions (
  closed_wednesday date primary key,
  makeup_date date not null unique,
  reason text not null default '会社休業日のため振替',
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  constraint kredo_point_bonus_closed_date_is_wednesday
    check (extract(isodow from closed_wednesday) = 3),
  constraint kredo_point_bonus_makeup_after_closed
    check (makeup_date > closed_wednesday)
);

alter table public.kredo_point_bonus_exceptions enable row level security;
revoke all on table public.kredo_point_bonus_exceptions from public, anon, authenticated;

create or replace function public.kredo_admin_list_point_bonus_exceptions()
returns table (
  closed_wednesday date,
  makeup_date date,
  reason text,
  created_at timestamptz
)
language plpgsql
security definer
set search_path = ''
as $function$
begin
  if auth.uid() is null or not public.kredo_admin_is_authorized() then
    raise exception 'admin_access_required' using errcode = '42501';
  end if;

  return query
    select e.closed_wednesday, e.makeup_date, e.reason, e.created_at
    from public.kredo_point_bonus_exceptions e
    order by e.closed_wednesday desc;
end;
$function$;

revoke all on function public.kredo_admin_list_point_bonus_exceptions() from public, anon;
grant execute on function public.kredo_admin_list_point_bonus_exceptions() to authenticated;

create or replace function public.kredo_admin_set_point_bonus_exception(
  p_closed_wednesday date,
  p_makeup_date date,
  p_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_reason text := left(coalesce(nullif(btrim(p_reason), ''), '会社休業日のため振替'), 120);
  v_result public.kredo_point_bonus_exceptions%rowtype;
begin
  if auth.uid() is null or not public.kredo_admin_is_authorized() then
    raise exception 'admin_access_required' using errcode = '42501';
  end if;

  if p_closed_wednesday is null
     or extract(isodow from p_closed_wednesday) <> 3 then
    raise exception 'closed_date_must_be_wednesday' using errcode = '22023';
  end if;
  if p_makeup_date is null or p_makeup_date <= p_closed_wednesday then
    raise exception 'makeup_date_must_be_after_closed_date' using errcode = '22023';
  end if;
  if exists (
    select 1 from public.kredo_point_bonus_exceptions e
    where e.makeup_date = p_closed_wednesday
       or e.closed_wednesday = p_makeup_date
  ) then
    raise exception 'bonus_date_conflict' using errcode = '23505';
  end if;

  insert into public.kredo_point_bonus_exceptions (
    closed_wednesday, makeup_date, reason, created_by, created_at
  ) values (
    p_closed_wednesday, p_makeup_date, v_reason, auth.uid(), now()
  )
  on conflict (closed_wednesday) do update
    set makeup_date = excluded.makeup_date,
        reason = excluded.reason,
        created_by = excluded.created_by,
        created_at = now()
  returning * into v_result;

  return jsonb_build_object(
    'closed_wednesday', v_result.closed_wednesday,
    'makeup_date', v_result.makeup_date,
    'reason', v_result.reason
  );
end;
$function$;

revoke all on function public.kredo_admin_set_point_bonus_exception(date, date, text) from public, anon;
grant execute on function public.kredo_admin_set_point_bonus_exception(date, date, text) to authenticated;

create or replace function public.kredo_admin_delete_point_bonus_exception(
  p_closed_wednesday date
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_deleted integer := 0;
begin
  if auth.uid() is null or not public.kredo_admin_is_authorized() then
    raise exception 'admin_access_required' using errcode = '42501';
  end if;

  delete from public.kredo_point_bonus_exceptions
   where closed_wednesday = p_closed_wednesday;

  get diagnostics v_deleted = row_count;
  return v_deleted = 1;
end;
$function$;

revoke all on function public.kredo_admin_delete_point_bonus_exception(date) from public, anon;
grant execute on function public.kredo_admin_delete_point_bonus_exception(date) to authenticated;

create or replace function public.kredo_get_point_bonus_info(p_quest_date date)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_is_closed_day boolean := false;
  v_is_makeup_day boolean := false;
  v_is_bonus_day boolean := false;
  v_reason text := null;
begin
  if p_quest_date is null then
    raise exception 'quest_date_required' using errcode = '22023';
  end if;

  select exists (
    select 1 from public.kredo_point_bonus_exceptions e
    where e.closed_wednesday = p_quest_date
  ) into v_is_closed_day;

  select e.reason
    into v_reason
    from public.kredo_point_bonus_exceptions e
   where e.makeup_date = p_quest_date
   limit 1;

  v_is_makeup_day := found;
  v_is_bonus_day :=
    v_is_makeup_day
    or (extract(isodow from p_quest_date) = 3 and not v_is_closed_day);

  return jsonb_build_object(
    'quest_date', p_quest_date,
    'is_bonus_day', v_is_bonus_day,
    'is_makeup_day', v_is_makeup_day,
    'is_closed_day', v_is_closed_day,
    'bonus_multiplier', case when v_is_bonus_day then 2 else 1 end,
    'reason', v_reason
  );
end;
$function$;

revoke all on function public.kredo_get_point_bonus_info(date) from public;
grant execute on function public.kredo_get_point_bonus_info(date) to anon, authenticated;

create or replace function public.kredo_complete_quest_session(p_quest_date date)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid := auth.uid();
  v_session public.kredo_quest_sessions%rowtype;
  v_attempt_id bigint;
  v_existing_points integer;
  v_base_earned integer;
  v_earned integer;
  v_total_points integer;
  v_display_name text;
  v_recorded boolean := false;
  v_is_closed_day boolean := false;
  v_is_makeup_day boolean := false;
  v_is_bonus_day boolean := false;
  v_bonus_multiplier integer := 1;
  v_reason text := null;
begin
  if v_user_id is null then
    raise exception 'login_required' using errcode = '42501';
  end if;

  select exists (
    select 1 from public.kredo_point_bonus_exceptions e
    where e.closed_wednesday = p_quest_date
  ) into v_is_closed_day;

  select e.reason
    into v_reason
    from public.kredo_point_bonus_exceptions e
   where e.makeup_date = p_quest_date
   limit 1;

  v_is_makeup_day := found;
  v_is_bonus_day :=
    v_is_makeup_day
    or (extract(isodow from p_quest_date) = 3 and not v_is_closed_day);
  v_bonus_multiplier := case when v_is_bonus_day then 2 else 1 end;

  select * into v_session
    from public.kredo_quest_sessions
   where user_id = v_user_id and quest_date = p_quest_date
   for update;
  if not found then
    raise exception 'quest_session_not_found' using errcode = 'P0002';
  end if;

  if v_session.status = 'completed' then
    select coalesce(p.total_points, 0) into v_total_points
      from public.profiles p where p.id = v_user_id;
    return jsonb_build_object(
      'recorded', false, 'already_completed', true,
      'points', v_session.points_awarded, 'total_points', coalesce(v_total_points, 0),
      'correct_count', v_session.correct_count, 'total_questions', 6,
      'boss_cleared', v_session.boss_done, 'status', 'completed',
      'is_bonus_day', v_is_bonus_day,
      'is_makeup_day', v_is_makeup_day,
      'bonus_multiplier', v_bonus_multiplier
    );
  end if;

  if v_session.current_question <> 5 or not v_session.boss_done
     or not (v_session.answers ? '0')
     or not (v_session.answers ? '1')
     or not (v_session.answers ? '2')
     or not (v_session.answers ? '3')
     or not (v_session.answers ? '4') then
    raise exception 'quest_not_complete' using errcode = 'P0001';
  end if;

  v_base_earned := 10 + (v_session.correct_count * 2) + 5;
  v_earned := v_base_earned * v_bonus_multiplier;

  insert into public.quiz_attempts (
    user_id, quest_date, correct_count, total_questions, boss_cleared, points
  ) values (
    v_user_id, p_quest_date, v_session.correct_count, 6, true, v_earned
  )
  on conflict (user_id, quest_date) do nothing
  returning id into v_attempt_id;

  if v_attempt_id is null then
    select q.points into v_existing_points
      from public.quiz_attempts q
     where q.user_id = v_user_id and q.quest_date = p_quest_date;
    v_earned := coalesce(v_existing_points, 0);
    v_recorded := false;
  else
    select coalesce(u.raw_user_meta_data->>'display_name', 'プレイヤー')
      into v_display_name
      from auth.users u where u.id = v_user_id;

    insert into public.profiles (id, display_name, total_points)
    values (v_user_id, coalesce(v_display_name, 'プレイヤー'), v_earned)
    on conflict (id) do update
      set total_points = coalesce(public.profiles.total_points, 0) + excluded.total_points,
          updated_at = now();

    v_recorded := true;
  end if;

  update public.kredo_quest_sessions
     set status = 'completed',
         points_awarded = v_earned,
         completed_at = now(),
         updated_at = now()
   where user_id = v_user_id and quest_date = p_quest_date;

  select coalesce(p.total_points, 0) into v_total_points
    from public.profiles p where p.id = v_user_id;

  return jsonb_build_object(
    'recorded', v_recorded, 'already_completed', not v_recorded,
    'points', v_earned, 'base_points', v_base_earned,
    'bonus_multiplier', case when v_recorded then v_bonus_multiplier else 1 end,
    'is_bonus_day', (v_recorded and v_is_bonus_day),
    'is_makeup_day', (v_recorded and v_is_makeup_day),
    'bonus_reason', case when v_recorded and v_is_makeup_day then v_reason else null end,
    'total_points', coalesce(v_total_points, 0),
    'correct_count', v_session.correct_count, 'total_questions', 6,
    'boss_cleared', true, 'status', 'completed'
  );
end;
$function$;

-- Existing quest-completion permissions are preserved by CREATE OR REPLACE.
