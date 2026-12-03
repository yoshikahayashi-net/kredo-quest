-- Admin-controlled full or partial refund for reward redemptions.
-- Refunds reduce player_customizations.spent_points; lifetime earned points
-- and monthly earned-point rankings remain unchanged.

create table if not exists private.kredo_reward_redemption_refunds (
  id bigint generated always as identity primary key,
  redemption_id bigint not null references public.kredo_reward_redemptions(id) on delete restrict,
  user_id uuid not null references auth.users(id) on delete restrict,
  admin_user_id uuid not null references auth.users(id) on delete restrict,
  points_refunded integer not null check (points_refunded > 0),
  balance_after bigint not null,
  reason text not null check (char_length(btrim(reason)) between 2 and 160),
  created_at timestamptz not null default now()
);

create index if not exists kredo_reward_redemption_refunds_redemption_idx
  on private.kredo_reward_redemption_refunds (redemption_id, created_at desc);

create index if not exists kredo_reward_redemption_refunds_user_idx
  on private.kredo_reward_redemption_refunds (user_id, created_at desc);

alter table private.kredo_reward_redemption_refunds enable row level security;
revoke all on table private.kredo_reward_redemption_refunds from public, anon, authenticated;

create or replace function public.kredo_admin_refund_reward_redemption(
  p_redemption_id bigint,
  p_points integer,
  p_reason text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user_id uuid;
  v_reward_name text;
  v_original_points integer;
  v_total_refunded integer;
  v_refundable integer;
  v_total_points bigint;
  v_spent_points bigint;
  v_balance_after bigint;
  v_refund_id bigint;
  v_reason text := btrim(coalesce(p_reason, ''));
begin
  if auth.uid() is null or not public.kredo_admin_is_authorized() then
    raise exception 'admin_access_required' using errcode = '42501';
  end if;

  if p_redemption_id is null or p_redemption_id <= 0 then
    raise exception 'invalid_redemption_id' using errcode = '22023';
  end if;
  if p_points is null or p_points < 1 or p_points > 5000 then
    raise exception 'invalid_refund_points' using errcode = '22023';
  end if;
  if char_length(v_reason) < 2 or char_length(v_reason) > 160 then
    raise exception 'refund_reason_required' using errcode = '22023';
  end if;

  -- Serialize refunds for this redemption and prevent concurrent over-refunds.
  select r.user_id, r.reward_name, r.points_spent
    into v_user_id, v_reward_name, v_original_points
  from public.kredo_reward_redemptions as r
  where r.id = p_redemption_id
  for update;

  if not found then
    raise exception 'redemption_not_found' using errcode = 'P0002';
  end if;

  -- Use the same user-balance lock order as redemption: profile, then spent ledger.
  select coalesce(p.total_points, 0)::bigint
    into v_total_points
  from public.profiles as p
  where p.id = v_user_id
  for update;

  if not found then
    raise exception 'profile_not_found' using errcode = 'P0002';
  end if;

  select coalesce(pc.spent_points, 0)::bigint
    into v_spent_points
  from public.player_customizations as pc
  where pc.user_id = v_user_id
  for update;

  if not found then
    raise exception 'spent_points_record_not_found' using errcode = 'P0002';
  end if;

  select coalesce(sum(f.points_refunded), 0)::integer
    into v_total_refunded
  from private.kredo_reward_redemption_refunds as f
  where f.redemption_id = p_redemption_id;

  v_refundable := greatest(0, v_original_points - v_total_refunded);

  if v_refundable <= 0 then
    raise exception 'redemption_fully_refunded' using errcode = '22023';
  end if;
  if p_points > v_refundable then
    raise exception 'refund_exceeds_remaining:%', v_refundable using errcode = '22023';
  end if;
  if v_spent_points < p_points then
    raise exception 'spent_points_ledger_inconsistent' using errcode = '23514';
  end if;

  update public.player_customizations as pc
     set spent_points = pc.spent_points - p_points,
         updated_at = now()
   where pc.user_id = v_user_id;

  v_balance_after := v_total_points - (v_spent_points - p_points);

  insert into private.kredo_reward_redemption_refunds
    (redemption_id, user_id, admin_user_id, points_refunded, balance_after, reason)
  values
    (p_redemption_id, v_user_id, auth.uid(), p_points, v_balance_after, v_reason)
  returning id into v_refund_id;

  return jsonb_build_object(
    'refund_id', v_refund_id,
    'redemption_id', p_redemption_id,
    'user_id', v_user_id,
    'reward_name', v_reward_name,
    'points_refunded', p_points,
    'total_refunded', v_total_refunded + p_points,
    'refundable_points', greatest(0, v_original_points - v_total_refunded - p_points),
    'total_points', v_total_points,
    'spent_points', v_spent_points - p_points,
    'balance_after', v_balance_after,
    'reason', v_reason
  );
end;
$function$;

revoke all on function public.kredo_admin_refund_reward_redemption(bigint, integer, text) from public, anon;
grant execute on function public.kredo_admin_refund_reward_redemption(bigint, integer, text) to authenticated;

create or replace function public.kredo_admin_list_redemptions_refund_state()
returns table (
  redemption_id bigint,
  user_id uuid,
  display_name text,
  user_email text,
  reward_name text,
  points_spent integer,
  balance_after bigint,
  redeemed_at timestamptz,
  points_refunded integer,
  points_refundable integer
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
    with refund_totals as (
      select f.redemption_id, sum(f.points_refunded)::integer as points_refunded
      from private.kredo_reward_redemption_refunds as f
      group by f.redemption_id
    )
    select
      r.id,
      r.user_id,
      coalesce(p.display_name, '')::text,
      coalesce(u.email, '')::text,
      r.reward_name,
      r.points_spent,
      r.balance_after,
      r.redeemed_at,
      coalesce(ft.points_refunded, 0)::integer,
      greatest(0, r.points_spent - coalesce(ft.points_refunded, 0))::integer
    from public.kredo_reward_redemptions as r
    left join public.profiles as p on p.id = r.user_id
    left join auth.users as u on u.id = r.user_id
    left join refund_totals as ft on ft.redemption_id = r.id
    order by r.redeemed_at desc
    limit 200;
end;
$function$;

revoke all on function public.kredo_admin_list_redemptions_refund_state() from public, anon;
grant execute on function public.kredo_admin_list_redemptions_refund_state() to authenticated;

create or replace function public.kredo_admin_recent_reward_refunds()
returns table (
  refund_id bigint,
  redemption_id bigint,
  user_id uuid,
  display_name text,
  user_email text,
  reward_name text,
  points_refunded integer,
  balance_after bigint,
  reason text,
  admin_email text,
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
    select
      f.id,
      f.redemption_id,
      f.user_id,
      coalesce(p.display_name, '')::text,
      coalesce(u.email, '')::text,
      r.reward_name,
      f.points_refunded,
      f.balance_after,
      f.reason,
      coalesce(a.email, '')::text,
      f.created_at
    from private.kredo_reward_redemption_refunds as f
    left join public.profiles as p on p.id = f.user_id
    left join public.kredo_reward_redemptions as r on r.id = f.redemption_id
    left join auth.users as u on u.id = f.user_id
    left join auth.users as a on a.id = f.admin_user_id
    order by f.created_at desc
    limit 100;
end;
$function$;

revoke all on function public.kredo_admin_recent_reward_refunds() from public, anon;
grant execute on function public.kredo_admin_recent_reward_refunds() to authenticated;

create or replace function public.kredo_user_reward_refund_history()
returns table (
  refund_id bigint,
  redemption_id bigint,
  reward_name text,
  points_refunded integer,
  reason text,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = ''
as $function$
  select
    f.id,
    f.redemption_id,
    r.reward_name,
    f.points_refunded,
    f.reason,
    f.created_at
  from private.kredo_reward_redemption_refunds as f
  join public.kredo_reward_redemptions as r on r.id = f.redemption_id
  where auth.uid() is not null
    and f.user_id = auth.uid()
  order by f.created_at desc;
$function$;

revoke all on function public.kredo_user_reward_refund_history() from public, anon;
grant execute on function public.kredo_user_reward_refund_history() to authenticated;
