-- CredoQuest admin enhancements
-- Applied to Supabase project kagxugwopysqdfnccujk.
-- Reference SQL only; do not re-run manually on the production project
-- unless intentionally rebuilding the database from a clean schema.

create or replace function public.kredo_admin_list_users_with_activity(
  p_search text default null,
  p_limit integer default 100,
  p_offset integer default 0
)
returns table(
  user_id uuid, display_name text, email text, total_points bigint,
  available_points bigint, attempt_count bigint, last_participation_at timestamptz,
  joined_at timestamptz, updated_at timestamptz, has_profile boolean
)
language plpgsql security definer set search_path = ''
as $function$
declare
  v_search text := nullif(trim(coalesce(p_search, '')), '');
begin
  if auth.uid() is null or not public.kredo_admin_is_authorized() then
    raise exception 'admin_access_required' using errcode = '42501';
  end if;
  return query
    select
      u.id, coalesce(p.display_name, '')::text, coalesce(u.email, '')::text,
      coalesce(p.total_points, 0)::bigint,
      greatest(0, coalesce(p.total_points, 0)::bigint - coalesce(pc.spent_points, 0)::bigint)::bigint,
      coalesce(attempts.count_value, 0)::bigint, attempts.last_participation_at,
      u.created_at, p.updated_at, (p.id is not null)
    from auth.users as u
    left join public.profiles as p on p.id = u.id
    left join public.player_customizations as pc on pc.user_id = u.id
    left join lateral (
      select count(*)::bigint as count_value,
        max(coalesce(qa.completed_at, qa.quest_date::timestamp at time zone 'Asia/Tokyo')) as last_participation_at
      from public.quiz_attempts as qa where qa.user_id = u.id
    ) as attempts on true
    where v_search is null
      or coalesce(p.display_name, '') ilike '%' || v_search || '%'
      or coalesce(u.email, '') ilike '%' || v_search || '%'
    order by coalesce(p.total_points, 0) desc, u.created_at desc
    limit least(greatest(coalesce(p_limit, 100), 1), 200)
    offset greatest(coalesce(p_offset, 0), 0);
end;
$function$;

revoke all on function public.kredo_admin_list_users_with_activity(text, integer, integer) from public, anon;
grant execute on function public.kredo_admin_list_users_with_activity(text, integer, integer) to authenticated;

create or replace function public.kredo_admin_list_redemptions_management(
  p_limit integer default 200, p_offset integer default 0
)
returns table(
  redemption_id bigint, user_id uuid, display_name text, user_email text, reward_name text,
  points_spent integer, balance_after bigint, redeemed_at timestamptz,
  points_refunded integer, points_refundable integer, fulfillment_status text,
  fulfilled_at timestamptz, fulfilled_by_email text, fulfillment_note text, total_count bigint
)
language plpgsql security definer set search_path = ''
as $function$
begin
  if auth.uid() is null or not public.kredo_admin_is_authorized() then
    raise exception 'admin_access_required' using errcode = '42501';
  end if;
  return query
    with refund_totals as (
      select f.redemption_id, sum(f.points_refunded)::integer as points_refunded
      from private.kredo_reward_redemption_refunds as f group by f.redemption_id
    )
    select
      r.id, r.user_id, coalesce(p.display_name, '')::text, coalesce(u.email, '')::text,
      r.reward_name, r.points_spent, r.balance_after, r.redeemed_at,
      coalesce(ft.points_refunded, 0)::integer,
      greatest(0, r.points_spent - coalesce(ft.points_refunded, 0))::integer,
      coalesce(r.fulfillment_status, 'pending')::text, r.fulfilled_at,
      coalesce(f.email, '')::text, r.fulfillment_note, count(*) over()::bigint
    from public.kredo_reward_redemptions as r
    left join public.profiles as p on p.id = r.user_id
    left join auth.users as u on u.id = r.user_id
    left join auth.users as f on f.id = r.fulfilled_by
    left join refund_totals as ft on ft.redemption_id = r.id
    order by r.redeemed_at desc, r.id desc
    limit least(greatest(coalesce(p_limit, 200), 1), 200)
    offset greatest(coalesce(p_offset, 0), 0);
end;
$function$;

revoke all on function public.kredo_admin_list_redemptions_management(integer, integer) from public, anon;
grant execute on function public.kredo_admin_list_redemptions_management(integer, integer) to authenticated;

-- Reuses the existing admin-only RPC:
-- public.kredo_admin_update_redemption_fulfillment(bigint, text, text)
-- with pending / processing / completed states.
