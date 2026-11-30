-- Monthly leaderboard RPC for Credo Quest.
-- Ranks points earned during the current Asia/Tokyo calendar month.
-- Includes quest points, daily login bonuses, and admin additions.
-- Does not update point balances or subtract redeemed points.

create or replace function public.kredo_monthly_leaderboard()
returns table (
  user_id uuid,
  display_name text,
  avatar_url text,
  monthly_points bigint
)
language sql
stable
security definer
set search_path = ''
as $function$
  with bounds as (
    select date_trunc('month', timezone('Asia/Tokyo', now()))::date as month_start
  ),
  earned_points as (
    select qa.user_id, coalesce(qa.points, 0)::bigint as points
    from public.quiz_attempts as qa
    cross join bounds as b
    where qa.quest_date >= b.month_start
      and qa.quest_date < (b.month_start + interval '1 month')::date

    union all

    select lb.user_id, coalesce(lb.points, 0)::bigint as points
    from private.kredo_daily_login_bonuses as lb
    cross join bounds as b
    where lb.bonus_date >= b.month_start
      and lb.bonus_date < (b.month_start + interval '1 month')::date

    union all

    select pa.user_id, coalesce(pa.points_added, 0)::bigint as points
    from public.kredo_admin_point_adjustments as pa
    cross join bounds as b
    where pa.created_at >= (b.month_start::timestamp at time zone 'Asia/Tokyo')
      and pa.created_at < (((b.month_start + interval '1 month')::date)::timestamp at time zone 'Asia/Tokyo')
  ),
  totals as (
    select ep.user_id, sum(ep.points)::bigint as monthly_points
    from earned_points as ep
    group by ep.user_id
    having sum(ep.points) > 0
  )
  select t.user_id, p.display_name, p.avatar_url, t.monthly_points
  from totals as t
  join public.profiles as p on p.id = t.user_id
  order by t.monthly_points desc, coalesce(p.display_name, '') asc, t.user_id
  limit 50;
$function$;

revoke all on function public.kredo_monthly_leaderboard() from public;
grant execute on function public.kredo_monthly_leaderboard() to anon, authenticated;

comment on function public.kredo_monthly_leaderboard() is
  'Returns top 50 monthly points earned in Asia/Tokyo. Includes quest points, daily login bonuses and admin additions; excludes reward redemptions and does not modify point balances.';
