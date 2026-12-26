-- REVIEW DRAFT ONLY.
-- This SQL is paired with index.html changes on branch fix/quest-security-localization-20261226.
-- Do not apply to the shared production Supabase project until tested on an isolated schema/database.
-- It makes server-side JST date/question selection authoritative while retaining a safe
-- compatibility overload for older clients that still send date/question-index arguments.
-- All changes are transactional. Preconditions are checked before persistent DDL or DML.

BEGIN;

DO $preflight$
DECLARE
  v_today date := (timezone('Asia/Tokyo', now()))::date;
BEGIN
  IF to_regclass('public.kredo_quest_sessions') IS NULL
     OR to_regclass('public.kredo_questions') IS NULL
     OR to_regclass('public.kredo_quest_answer_keys') IS NULL
     OR to_regclass('public.profiles') IS NULL THEN
    RAISE EXCEPTION 'quest_hardening_preflight_missing_required_table';
  END IF;

  IF to_regprocedure('public.kredo_quest_session_payload(uuid,date)') IS NULL
     OR to_regprocedure('public.kredo_submit_quest_answer(date,integer,integer)') IS NULL
     OR to_regprocedure('public.kredo_advance_quest_session(date,integer)') IS NULL
     OR to_regprocedure('public.kredo_submit_quest_boss_answer(date,integer)') IS NULL
     OR to_regprocedure('public.kredo_complete_quest_session(date)') IS NULL
     OR to_regprocedure('public.kredo_monthly_leaderboard()') IS NULL
     OR to_regprocedure('public.kredo_start_or_resume_quest(date,integer[])') IS NULL THEN
    RAISE EXCEPTION 'quest_hardening_preflight_missing_expected_rpc';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.kredo_questions AS q
    LEFT JOIN public.kredo_quest_answer_keys AS k
      ON k.question_index = q.game_index
    WHERE q.is_active IS TRUE
      AND q.game_index >= 0
      AND (k.question_index IS NULL OR k.correct_option NOT BETWEEN 0 AND 3)
  ) THEN
    RAISE EXCEPTION 'quest_hardening_preflight_active_question_key_missing_or_invalid';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.kredo_quest_answer_keys
    WHERE question_index = -1
      AND correct_option BETWEEN 0 AND 3
  ) THEN
    RAISE EXCEPTION 'quest_hardening_preflight_boss_key_missing_or_invalid';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.kredo_quest_sessions
    WHERE quest_date IN (v_today - 1, v_today)
    GROUP BY quest_date
    HAVING count(DISTINCT question_indices) > 1
  ) THEN
    RAISE EXCEPTION 'quest_hardening_preflight_inconsistent_existing_daily_sets';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.kredo_quest_sessions
    WHERE quest_date IN (v_today - 1, v_today)
      AND cardinality(question_indices) <> 5
  ) THEN
    RAISE EXCEPTION 'quest_hardening_preflight_invalid_existing_daily_set_length';
  END IF;
END;
$preflight$;

CREATE SCHEMA IF NOT EXISTS private;

CREATE TABLE IF NOT EXISTS private.kredo_daily_question_sets (
  quest_date date PRIMARY KEY,
  question_indices integer[] NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT kredo_daily_question_sets_five_distinct
    CHECK (array_length(question_indices, 1) = 5 AND cardinality(question_indices) = 5)
);

ALTER TABLE private.kredo_daily_question_sets ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.kredo_daily_question_sets FROM PUBLIC, anon, authenticated;

-- Preserve the already-issued daily question set for today and yesterday when
-- every existing session on that date agrees. This prevents a mid-day rollout
-- from giving new starters a different set than users who already started.
WITH seed_dates(quest_date) AS (
  VALUES
    ((timezone('Asia/Tokyo', now()))::date - 1),
    ((timezone('Asia/Tokyo', now()))::date)
),
consistent_sets AS (
  SELECT d.quest_date
  FROM seed_dates AS d
  WHERE EXISTS (
    SELECT 1 FROM public.kredo_quest_sessions AS s
    WHERE s.quest_date = d.quest_date
  )
    AND (
      SELECT count(DISTINCT s2.question_indices)
      FROM public.kredo_quest_sessions AS s2
      WHERE s2.quest_date = d.quest_date
    ) = 1
)
INSERT INTO private.kredo_daily_question_sets (quest_date, question_indices)
SELECT c.quest_date, (
  SELECT s3.question_indices
  FROM public.kredo_quest_sessions AS s3
  WHERE s3.quest_date = c.quest_date
  LIMIT 1
)
FROM consistent_sets AS c
ON CONFLICT (quest_date) DO NOTHING;

CREATE OR REPLACE FUNCTION private.kredo_assert_today_quest_date(p_quest_date date)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF p_quest_date IS NULL
     OR p_quest_date <> (timezone('Asia/Tokyo', now()))::date THEN
    RAISE EXCEPTION 'quest_date_must_be_today' USING ERRCODE = '22023';
  END IF;
END;
$function$;

REVOKE ALL ON FUNCTION private.kredo_assert_today_quest_date(date) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.kredo_select_daily_question_indices(
  p_quest_date date,
  p_excluded_indices integer[] DEFAULT '{}'::integer[]
)
RETURNS integer[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_indices integer[];
BEGIN
  WITH RECURSIVE
  -- Use protected answer keys as the grading source; balance_key is metadata only.
  -- Keep the six original themes and the legacy handling for admin-added questions.
  eligible AS (
    SELECT
      q.game_index,
      CASE
        WHEN q.game_index IN (0, 5, 9, 11, 19, 27) THEN
          CASE k.correct_option
            WHEN 0 THEN 0 WHEN 1 THEN 1 WHEN 2 THEN 3 WHEN 3 THEN 2
          END
        WHEN q.game_index IN (1, 7, 18, 26) THEN
          CASE k.correct_option
            WHEN 0 THEN 2 WHEN 1 THEN 1 WHEN 2 THEN 0 WHEN 3 THEN 3
          END
        WHEN q.game_index IN (2, 12) THEN
          CASE k.correct_option
            WHEN 0 THEN 0 WHEN 1 THEN 2 WHEN 2 THEN 1 WHEN 3 THEN 3
          END
        -- New admin-added questions have no legacy answer remapping:
        -- their protected answer key is already the visible A-D index.
        ELSE k.correct_option
      END AS visible_correct_option,
      CASE
        WHEN q.game_index IN (0, 4, 7, 8) THEN 1
        WHEN q.game_index IN (1, 14, 19) THEN 2
        WHEN q.game_index IN (2, 12, 15, 20, 23, 24) THEN 3
        WHEN q.game_index IN (3, 5, 6, 9, 10, 21) THEN 4
        WHEN q.game_index IN (11, 13, 16, 22, 25, 26, 27) THEN 5
        WHEN q.game_index IN (17, 18) THEN 6
        WHEN coalesce(array_length(q.credo_items, 1), 0) = 1
             AND q.credo_items[1] = '顧客本位' THEN 2
        WHEN coalesce(array_length(q.credo_items, 1), 0) = 1
             AND q.credo_items[1] = '社員重視' THEN 3
        WHEN coalesce(array_length(q.credo_items, 1), 0) = 1
             AND q.credo_items[1] = '独自能力' THEN 4
        WHEN coalesce(array_length(q.credo_items, 1), 0) = 1
             AND q.credo_items[1] = '社会との調和' THEN 1
        ELSE 6
      END AS group_order
    FROM public.kredo_questions AS q
    JOIN public.kredo_quest_answer_keys AS k
      ON k.question_index = q.game_index
    WHERE q.is_active IS TRUE
      AND q.game_index >= 0
      AND q.balance_key BETWEEN 0 AND 3
      AND jsonb_typeof(q.choices) = 'array'
      AND jsonb_array_length(q.choices) = 4
      AND NOT EXISTS (
        SELECT 1
        FROM jsonb_array_elements_text(q.choices) AS c(choice_text)
        WHERE btrim(c.choice_text) = ''
      )
      AND NOT (q.game_index = ANY(coalesce(p_excluded_indices, ARRAY[]::integer[])))
  ),
  picks(last_group_order, indices, correct_options, depth) AS (
    SELECT 0, ARRAY[]::integer[], ARRAY[]::integer[], 0
    UNION ALL
    SELECT e.group_order,
           p.indices || e.game_index,
           p.correct_options || e.visible_correct_option,
           p.depth + 1
    FROM picks AS p
    JOIN eligible AS e ON e.group_order > p.last_group_order
    WHERE p.depth < 5
  ),
  valid AS (
    SELECT indices
    FROM picks
    WHERE depth = 5
      AND (SELECT count(DISTINCT option_value)
           FROM unnest(correct_options) AS option_rows(option_value)) = 4
      AND (SELECT count(*)
           FROM unnest(correct_options) AS option_rows(option_value)
           WHERE option_value = 1) = 1
  )
  SELECT indices
    INTO v_indices
    FROM valid
   ORDER BY md5(p_quest_date::text || ':' || array_to_string(indices, ','))
   LIMIT 1;

  IF v_indices IS NULL AND cardinality(coalesce(p_excluded_indices, ARRAY[]::integer[])) > 0 THEN
    RETURN private.kredo_select_daily_question_indices(p_quest_date, ARRAY[]::integer[]);
  END IF;

  IF v_indices IS NULL THEN
    RAISE EXCEPTION 'daily_question_set_unavailable';
  END IF;

  SELECT array_agg(selected_index ORDER BY md5(p_quest_date::text || ':' || selected_index::text))
    INTO v_indices
    FROM unnest(v_indices) AS picked(selected_index);

  RETURN v_indices;
END;
$function$;

REVOKE ALL ON FUNCTION private.kredo_select_daily_question_indices(date, integer[]) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.kredo_get_daily_quest_question_indices()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_quest_date date := (timezone('Asia/Tokyo', now()))::date;
  v_indices integer[];
  v_previous_indices integer[];
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('kredo_daily_question_set:' || v_quest_date::text, 0));

  SELECT question_indices
    INTO v_indices
    FROM private.kredo_daily_question_sets
   WHERE quest_date = v_quest_date;

  IF NOT FOUND THEN
    SELECT question_indices
      INTO v_previous_indices
      FROM private.kredo_daily_question_sets
     WHERE quest_date = v_quest_date - 1;

    v_indices := private.kredo_select_daily_question_indices(
      v_quest_date,
      coalesce(v_previous_indices, ARRAY[]::integer[])
    );

    INSERT INTO private.kredo_daily_question_sets (quest_date, question_indices)
    VALUES (v_quest_date, v_indices)
    ON CONFLICT (quest_date) DO NOTHING;

    SELECT question_indices
      INTO v_indices
      FROM private.kredo_daily_question_sets
     WHERE quest_date = v_quest_date;
  END IF;

  RETURN jsonb_build_object(
    'quest_date', v_quest_date,
    'question_indices', to_jsonb(v_indices)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_get_daily_quest_question_indices() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.kredo_get_daily_quest_question_indices() TO anon, authenticated;

-- The existing date/indices signature is replaced below with a compatibility wrapper.
-- It deliberately ignores client-supplied values and delegates to the server-owned function.

CREATE OR REPLACE FUNCTION public.kredo_start_or_resume_quest()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_daily_payload jsonb;
  v_quest_date date;
  v_question_indices integer[];
  v_attempt public.quiz_attempts%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'login_required' USING ERRCODE = '42501';
  END IF;

  v_daily_payload := public.kredo_get_daily_quest_question_indices();
  v_quest_date := (v_daily_payload ->> 'quest_date')::date;

  SELECT array_agg(question_index::integer ORDER BY ordinality)
    INTO v_question_indices
    FROM jsonb_array_elements_text(v_daily_payload -> 'question_indices')
         WITH ORDINALITY AS question_set(question_index, ordinality);

  IF array_length(v_question_indices, 1) IS DISTINCT FROM 5 THEN
    RAISE EXCEPTION 'invalid_daily_question_set' USING ERRCODE = '22023';
  END IF;

  IF public.kredo_quest_session_payload(v_user_id, v_quest_date) IS NOT NULL THEN
    RETURN public.kredo_quest_session_payload(v_user_id, v_quest_date);
  END IF;

  SELECT *
    INTO v_attempt
    FROM public.quiz_attempts AS q
   WHERE q.user_id = v_user_id
     AND q.quest_date = v_quest_date;

  IF FOUND THEN
    RETURN jsonb_build_object(
      'status', 'completed',
      'quest_date', v_quest_date,
      'question_indices', to_jsonb(v_question_indices),
      'current_question', 5,
      'answers', '{}'::jsonb,
      'correct_count', coalesce(v_attempt.correct_count, 0),
      'combo', 0,
      'max_combo', 0,
      'boss_done', coalesce(v_attempt.boss_cleared, false),
      'boss_attempts', 0,
      'last_boss_option', CASE WHEN v_attempt.boss_cleared THEN 1 ELSE NULL END,
      'points_awarded', coalesce(v_attempt.points, 0)
    );
  END IF;

  INSERT INTO public.kredo_quest_sessions (user_id, quest_date, question_indices)
  VALUES (v_user_id, v_quest_date, v_question_indices)
  ON CONFLICT (user_id, quest_date) DO NOTHING;

  RETURN public.kredo_quest_session_payload(v_user_id, v_quest_date);
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_start_or_resume_quest() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.kredo_start_or_resume_quest() TO authenticated;

-- Backward-compatible endpoint for already-open production pages / stale browser caches.
-- Client-supplied date and question indices are intentionally ignored.
CREATE OR REPLACE FUNCTION public.kredo_start_or_resume_quest(
  p_quest_date date,
  p_question_indices integer[]
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO ''
AS $function$
BEGIN
  RETURN public.kredo_start_or_resume_quest();
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_start_or_resume_quest(date, integer[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.kredo_start_or_resume_quest(date, integer[]) TO authenticated;

CREATE OR REPLACE FUNCTION public.kredo_submit_quest_answer(p_quest_date date, p_question_number integer, p_selected_option integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user_id uuid := auth.uid();
  v_session public.kredo_quest_sessions%rowtype;
  v_correct_option integer;
  v_is_correct boolean;
  v_key text;
begin
  if v_user_id is null then
    raise exception 'login_required' using errcode = '42501';
  end if;
  perform private.kredo_assert_today_quest_date(p_quest_date);
  if p_question_number not between 0 and 4 or p_selected_option not between 0 and 3 then
    raise exception 'invalid_answer' using errcode = '22023';
  end if;

  select * into v_session
    from public.kredo_quest_sessions
   where user_id = v_user_id and quest_date = p_quest_date
   for update;
  if not found then raise exception 'quest_session_not_found' using errcode = 'P0002'; end if;
  if v_session.status = 'completed' then raise exception 'quest_already_completed' using errcode = 'P0001'; end if;
  if v_session.current_question <> p_question_number then
    raise exception 'invalid_question_position' using errcode = '22023';
  end if;

  v_key := p_question_number::text;
  if v_session.answers ? v_key then
    return public.kredo_quest_session_payload(v_user_id, p_quest_date);
  end if;

  select k.correct_option into v_correct_option
    from public.kredo_quest_answer_keys k
   where k.question_index = v_session.question_indices[p_question_number + 1];
  if not found then raise exception 'question_key_not_found' using errcode = 'P0002'; end if;

  v_is_correct := (p_selected_option = v_correct_option);

  update public.kredo_quest_sessions
     set answers = jsonb_set(
           coalesce(answers, '{}'::jsonb),
           array[v_key],
           jsonb_build_object('selected',p_selected_option,'correct',v_is_correct,'correct_option',v_correct_option),
           true
         ),
         correct_count = correct_count + case when v_is_correct then 1 else 0 end,
         combo = case when v_is_correct then combo + 1 else 0 end,
         max_combo = greatest(max_combo, case when v_is_correct then combo + 1 else 0 end),
         updated_at = now()
   where user_id = v_user_id and quest_date = p_quest_date;

  return public.kredo_quest_session_payload(v_user_id, p_quest_date);
end;
$function$;


CREATE OR REPLACE FUNCTION public.kredo_advance_quest_session(p_quest_date date, p_question_number integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.kredo_quest_sessions%ROWTYPE;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'login_required' USING ERRCODE = '42501'; END IF;
  PERFORM private.kredo_assert_today_quest_date(p_quest_date);
  IF p_question_number NOT BETWEEN 0 AND 4 THEN RAISE EXCEPTION 'invalid_question_position' USING ERRCODE = '22023'; END IF;

  SELECT * INTO v_session
    FROM public.kredo_quest_sessions
   WHERE user_id = v_user_id AND quest_date = p_quest_date
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'quest_session_not_found' USING ERRCODE = 'P0002'; END IF;
  IF v_session.status = 'completed' THEN RAISE EXCEPTION 'quest_already_completed' USING ERRCODE = 'P0001'; END IF;
  IF v_session.current_question <> p_question_number THEN
    RETURN public.kredo_quest_session_payload(v_user_id, p_quest_date);
  END IF;
  IF NOT (v_session.answers ? p_question_number::text) THEN
    RAISE EXCEPTION 'answer_required_before_advance' USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.kredo_quest_sessions
     SET current_question = p_question_number + 1,
         updated_at = now()
   WHERE user_id = v_user_id AND quest_date = p_quest_date;

  RETURN public.kredo_quest_session_payload(v_user_id, p_quest_date);
END;
$function$;


CREATE OR REPLACE FUNCTION public.kredo_submit_quest_boss_answer(p_quest_date date, p_selected_option integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.kredo_quest_sessions%ROWTYPE;
  v_correct_option integer;
  v_is_correct boolean;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'login_required' USING ERRCODE = '42501'; END IF;
  PERFORM private.kredo_assert_today_quest_date(p_quest_date);
  IF p_selected_option NOT BETWEEN 0 AND 3 THEN RAISE EXCEPTION 'invalid_boss_answer' USING ERRCODE = '22023'; END IF;

  SELECT * INTO v_session
    FROM public.kredo_quest_sessions
   WHERE user_id = v_user_id AND quest_date = p_quest_date
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'quest_session_not_found' USING ERRCODE = 'P0002'; END IF;
  IF v_session.status = 'completed' THEN RAISE EXCEPTION 'quest_already_completed' USING ERRCODE = 'P0001'; END IF;
  IF v_session.current_question <> 5 THEN RAISE EXCEPTION 'boss_not_unlocked' USING ERRCODE = '22023'; END IF;
  IF v_session.boss_done THEN RETURN public.kredo_quest_session_payload(v_user_id, p_quest_date); END IF;

  SELECT k.correct_option INTO v_correct_option
    FROM public.kredo_quest_answer_keys k
   WHERE k.question_index = -1;
  IF NOT FOUND THEN RAISE EXCEPTION 'boss_key_not_found' USING ERRCODE = 'P0002'; END IF;

  v_is_correct := (p_selected_option = v_correct_option);
  UPDATE public.kredo_quest_sessions
     SET boss_done = v_is_correct,
         boss_attempts = boss_attempts + 1,
         last_boss_option = p_selected_option,
         updated_at = now()
   WHERE user_id = v_user_id AND quest_date = p_quest_date;

  RETURN public.kredo_quest_session_payload(v_user_id, p_quest_date);
END;
$function$;


CREATE OR REPLACE FUNCTION public.kredo_complete_quest_session(p_quest_date date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  perform private.kredo_assert_today_quest_date(p_quest_date);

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


CREATE OR REPLACE FUNCTION public.kredo_quest_session_payload(p_user_id uuid, p_quest_date date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'quest_date', s.quest_date,
    'status', s.status,
    'question_indices', to_jsonb(s.question_indices),
    'current_question', s.current_question,
    'answers', s.answers,
    'correct_count', s.correct_count,
    'combo', s.combo,
    'max_combo', s.max_combo,
    'boss_done', s.boss_done,
    'boss_attempts', s.boss_attempts,
    'last_boss_option', s.last_boss_option,
    'points_awarded', s.points_awarded
  )
  FROM public.kredo_quest_sessions s
  WHERE s.user_id = p_user_id AND s.quest_date = p_quest_date;
$function$;


CREATE OR REPLACE FUNCTION public.kredo_monthly_leaderboard()
 RETURNS TABLE(user_id uuid, display_name text, avatar_url text, monthly_points bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  WITH bounds AS (
    SELECT date_trunc('month', timezone('Asia/Tokyo', now()))::date AS month_start
  ),
  earned_points AS (
    SELECT
      qa.user_id,
      coalesce(qa.points, 0)::bigint AS points
    FROM public.quiz_attempts AS qa
    CROSS JOIN bounds AS b
    WHERE qa.quest_date >= b.month_start
      AND qa.quest_date < (b.month_start + interval '1 month')::date
      AND qa.quest_date <= (timezone('Asia/Tokyo', now()))::date

    UNION ALL

    SELECT
      lb.user_id,
      coalesce(lb.points, 0)::bigint AS points
    FROM private.kredo_daily_login_bonuses AS lb
    CROSS JOIN bounds AS b
    WHERE lb.bonus_date >= b.month_start
      AND lb.bonus_date <= (timezone('Asia/Tokyo', now()))::date
      AND lb.bonus_date < (b.month_start + interval '1 month')::date

    UNION ALL

    SELECT
      pa.user_id,
      coalesce(pa.points_added, 0)::bigint AS points
    FROM public.kredo_admin_point_adjustments AS pa
    CROSS JOIN bounds AS b
    WHERE pa.created_at >= (b.month_start::timestamp AT TIME ZONE 'Asia/Tokyo')
      AND pa.created_at < (((b.month_start + interval '1 month')::date)::timestamp AT TIME ZONE 'Asia/Tokyo')
  ),
  totals AS (
    SELECT ep.user_id, sum(ep.points)::bigint AS monthly_points
    FROM earned_points AS ep
    GROUP BY ep.user_id
    HAVING sum(ep.points) > 0
  )
  SELECT
    CASE
      WHEN auth.uid() = t.user_id THEN t.user_id
      ELSE NULL::uuid
    END AS user_id,
    p.display_name,
    p.avatar_url,
    t.monthly_points
  FROM totals AS t
  JOIN public.profiles AS p ON p.id = t.user_id
  ORDER BY t.monthly_points DESC, coalesce(p.display_name, '') ASC, t.user_id
  LIMIT 50;
$function$;



-- Profiles: direct table reads are private to the signed-in owner.
-- The public ranking remains available through kredo_monthly_leaderboard(),
-- which returns only the leaderboard fields required by the UI.
DROP POLICY IF EXISTS profiles_select_public ON public.profiles;
DROP POLICY IF EXISTS profiles_select_own ON public.profiles;
CREATE POLICY profiles_select_own
  ON public.profiles
  FOR SELECT
  TO authenticated
  USING ((SELECT auth.uid()) = id);

DROP POLICY IF EXISTS profiles_insert_own ON public.profiles;
CREATE POLICY profiles_insert_own
  ON public.profiles
  FOR INSERT
  TO authenticated
  WITH CHECK ((SELECT auth.uid()) = id);

-- profiles_update_own already restricts updates to the caller's own row.
-- The older public-targeted display-name policy is redundant.
DROP POLICY IF EXISTS profiles_update_own_display_name ON public.profiles;

-- Remove the existing column-level SELECT grants from anon as well as any
-- table-level grant. RLS alone is not a substitute for least-privilege grants.
REVOKE SELECT (id, display_name, total_points, updated_at)
  ON TABLE public.profiles FROM anon;
REVOKE SELECT ON TABLE public.profiles FROM anon;

-- Replace row-by-row auth.uid() calls with initplan-friendly scalar subqueries.
-- Access rules stay the same; this addresses the current Auth RLS initialization-plan warnings.
DROP POLICY IF EXISTS attempts_select_own ON public.quiz_attempts;
CREATE POLICY attempts_select_own
  ON public.quiz_attempts
  FOR SELECT
  TO public
  USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "Users can read own customization" ON public.player_customizations;
CREATE POLICY "Users can read own customization"
  ON public.player_customizations
  FOR SELECT
  TO authenticated
  USING ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "Users can insert own customization" ON public.player_customizations;
CREATE POLICY "Users can insert own customization"
  ON public.player_customizations
  FOR INSERT
  TO authenticated
  WITH CHECK ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "Users can update own customization" ON public.player_customizations;
CREATE POLICY "Users can update own customization"
  ON public.player_customizations
  FOR UPDATE
  TO authenticated
  USING ((SELECT auth.uid()) = user_id)
  WITH CHECK ((SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "Users can read own reward redemptions" ON public.kredo_reward_redemptions;
CREATE POLICY "Users can read own reward redemptions"
  ON public.kredo_reward_redemptions
  FOR SELECT
  TO authenticated
  USING ((SELECT auth.uid()) IS NOT NULL AND (SELECT auth.uid()) = user_id);

DROP POLICY IF EXISTS "Users can read own point adjustments" ON public.kredo_admin_point_adjustments;
CREATE POLICY "Users can read own point adjustments"
  ON public.kredo_admin_point_adjustments
  FOR SELECT
  TO authenticated
  USING ((SELECT auth.uid()) IS NOT NULL AND (SELECT auth.uid()) = user_id);

-- Ask PostgREST to reload its RPC/schema cache after the committed DDL.
NOTIFY pgrst, 'reload schema';

COMMIT;

