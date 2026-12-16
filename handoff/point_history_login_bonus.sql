-- クレドクエスト：ログインボーナスのポイント履歴参照
-- private.kredo_daily_login_bonuses は非公開のまま維持し、
-- ログイン中ユーザー本人の履歴のみを返すRPCを公開する。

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
  select
    b.bonus_date,
    b.points,
    b.awarded_at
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
