-- クイズ投稿一覧の閲覧権限を管理者にも付与する
-- 適用日：2026-12-23（共有Supabaseに適用済み）
-- 変更範囲：一覧の閲覧のみ。審査更新RPCの権限は変更しない。

create or replace function public.kredo_quiz_reviewer_list_submissions(p_status text default null)
returns table (
  id bigint,
  user_id uuid,
  display_name text,
  user_email text,
  credo_item text,
  question text,
  answer_explanation text,
  choices text[],
  correct_option smallint,
  status text,
  review_comment text,
  points_awarded integer,
  created_at timestamptz,
  reviewed_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $function$
begin
  if auth.uid() is null
     or not (
       public.kredo_admin_is_authorized()
       or public.kredo_quiz_reviewer_is_authorized()
     ) then
    raise exception 'quiz_submission_list_access_required' using errcode = '42501';
  end if;

  if p_status is not null
     and p_status not in ('submitted','under_review','accepted','rejected') then
    raise exception 'invalid_submission_status' using errcode = '22023';
  end if;

  return query
    select s.id,
           s.user_id,
           coalesce(p.display_name, 'プレイヤー')::text,
           u.email::text,
           s.credo_item,
           s.question,
           s.answer_explanation,
           s.choices,
           s.correct_option,
           s.status,
           s.review_comment,
           s.points_awarded,
           s.created_at,
           s.reviewed_at
    from public.kredo_quiz_submissions s
    left join public.profiles p on p.id = s.user_id
    left join auth.users u on u.id = s.user_id
    where p_status is null or s.status = p_status
    order by
      case s.status
        when 'submitted' then 0
        when 'under_review' then 1
        when 'accepted' then 2
        else 3
      end,
      s.created_at desc;
end;
$function$;

revoke all on function public.kredo_quiz_reviewer_list_submissions(text) from public, anon;
grant execute on function public.kredo_quiz_reviewer_list_submissions(text) to authenticated;
