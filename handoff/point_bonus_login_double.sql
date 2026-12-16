-- クレドクエスト：ログインボーナスもポイント2倍デー対象にする
-- 通常日2pt、水曜・登録済み振替日4pt。
-- 当日に先に2ptを受け取っていたユーザーには差額2ptだけ加算する。

alter table private.kredo_daily_login_bonuses
  drop constraint if exists kredo_daily_login_bonuses_points_check;
alter table private.kredo_daily_login_bonuses
  add constraint kredo_daily_login_bonuses_points_check
  check (points in (2, 4));

create or replace function public.kredo_claim_daily_login_bonus()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid := auth.uid();
  v_bonus_date date := (now() at time zone 'Asia/Tokyo')::date;
  v_total bigint;
  v_rows integer := 0;
  v_awarded boolean := false;
  v_is_closed_day boolean := false;
  v_is_makeup_day boolean := false;
  v_is_bonus_day boolean := false;
  v_base_points integer := 2;
  v_bonus_multiplier integer := 1;
  v_bonus_points integer := 2;
  v_existing_points integer := 0;
  v_points_added integer := 0;
begin
  if v_user_id is null then
    raise exception 'login_required' using errcode = '42501';
  end if;

  select coalesce(p.total_points, 0)::bigint
    into v_total
  from public.profiles p
  where p.id = v_user_id
  for update;
  if not found then
    raise exception 'profile_not_found' using errcode = 'P0002';
  end if;

  select exists (
    select 1 from public.kredo_point_bonus_exceptions e
    where e.closed_wednesday = v_bonus_date
  ) into v_is_closed_day;

  select exists (
    select 1 from public.kredo_point_bonus_exceptions e
    where e.makeup_date = v_bonus_date
  ) into v_is_makeup_day;

  v_is_bonus_day :=
    v_is_makeup_day
    or (extract(isodow from v_bonus_date) = 3 and not v_is_closed_day);
  v_bonus_multiplier := case when v_is_bonus_day then 2 else 1 end;
  v_bonus_points := v_base_points * v_bonus_multiplier;

  select b.points
    into v_existing_points
  from private.kredo_daily_login_bonuses b
  where b.user_id = v_user_id
    and b.bonus_date = v_bonus_date
  for update;

  if not found then
    insert into private.kredo_daily_login_bonuses (user_id, bonus_date, points)
    values (v_user_id, v_bonus_date, v_bonus_points)
    on conflict (user_id, bonus_date) do nothing;
    get diagnostics v_rows = row_count;

    if v_rows = 1 then
      v_points_added := v_bonus_points;
    else
      select b.points into v_existing_points
      from private.kredo_daily_login_bonuses b
      where b.user_id = v_user_id
        and b.bonus_date = v_bonus_date
      for update;
    end if;
  end if;

  if v_points_added = 0
     and coalesce(v_existing_points, 0) < v_bonus_points
     and v_rows = 0 then
    update private.kredo_daily_login_bonuses b
       set points = v_bonus_points
     where b.user_id = v_user_id
       and b.bonus_date = v_bonus_date
       and b.points = v_existing_points;
    get diagnostics v_rows = row_count;

    if v_rows = 1 then
      v_points_added := v_bonus_points - coalesce(v_existing_points, 0);
    end if;
  end if;

  if v_points_added > 0 then
    update public.profiles p
       set total_points = coalesce(p.total_points, 0) + v_points_added,
           updated_at = now()
     where p.id = v_user_id
     returning p.total_points::bigint into v_total;
    v_awarded := true;
  end if;

  return jsonb_build_object(
    'awarded', v_awarded,
    'points', v_points_added,
    'base_points', v_base_points,
    'bonus_points', v_bonus_points,
    'bonus_multiplier', v_bonus_multiplier,
    'is_bonus_day', v_is_bonus_day,
    'is_makeup_day', v_is_makeup_day,
    'bonus_date', v_bonus_date,
    'total_points', v_total
  );
end;
$function$;

revoke all on function public.kredo_claim_daily_login_bonus() from public;
revoke all on function public.kredo_claim_daily_login_bonus() from anon;
grant execute on function public.kredo_claim_daily_login_bonus() to authenticated;
comment on function public.kredo_claim_daily_login_bonus()
is 'Awards 2 daily login points, or 4 on a configured point double day; safely tops up an earlier same-day 2-point claim.';

-- すでに今日2ptを受け取った人には、2倍デーの不足分だけを加える。
do $backfill$
declare
  v_today date := (now() at time zone 'Asia/Tokyo')::date;
  v_is_closed_day boolean := false;
  v_is_makeup_day boolean := false;
  v_is_bonus_day boolean := false;
  v_bonus record;
  v_delta integer;
begin
  select exists (
    select 1 from public.kredo_point_bonus_exceptions e
    where e.closed_wednesday = v_today
  ) into v_is_closed_day;

  select exists (
    select 1 from public.kredo_point_bonus_exceptions e
    where e.makeup_date = v_today
  ) into v_is_makeup_day;

  v_is_bonus_day :=
    v_is_makeup_day
    or (extract(isodow from v_today) = 3 and not v_is_closed_day);

  if v_is_bonus_day then
    for v_bonus in
      select b.user_id, b.points
      from private.kredo_daily_login_bonuses b
      where b.bonus_date = v_today
        and b.points < 4
      for update
    loop
      v_delta := 4 - v_bonus.points;

      update private.kredo_daily_login_bonuses b
         set points = 4
       where b.user_id = v_bonus.user_id
         and b.bonus_date = v_today
         and b.points = v_bonus.points;

      if found then
        update public.profiles p
           set total_points = coalesce(p.total_points, 0) + v_delta,
               updated_at = now()
         where p.id = v_bonus.user_id;
        if not found then
          raise exception 'profile_not_found_during_login_bonus_backfill';
        end if;
      end if;
    end loop;
  end if;
end;
$backfill$;

-- 本人のログイン履歴のみ返すRPC。元テーブルはprivateのまま。
create or replace function public.kredo_user_daily_login_bonus_history()
returns table (
  bonus_date date,
  points integer,
  awarded_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $function$
  select b.bonus_date, b.points, b.awarded_at
  from private.kredo_daily_login_bonuses as b
  where auth.uid() is not null
    and b.user_id = auth.uid()
  order by b.awarded_at desc
  limit 1000;
$function$;

revoke all on function public.kredo_user_daily_login_bonus_history() from public;
revoke all on function public.kredo_user_daily_login_bonus_history() from anon;
grant execute on function public.kredo_user_daily_login_bonus_history() to authenticated;
comment on function public.kredo_user_daily_login_bonus_history()
is 'Returns the signed-in user’s own daily login bonus history; the source table remains private.';
