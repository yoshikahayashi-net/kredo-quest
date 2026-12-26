-- Kredo Quest: remove client-supplied answer selection and enforce JST quest dates.
-- This file is a migration artifact only. Do not apply to the shared production project
-- until it has been tested against an isolated Supabase development branch.

BEGIN;

CREATE TABLE IF NOT EXISTS public.kredo_daily_question_sets (
  quest_date date PRIMARY KEY,
  question_indices integer[] NOT NULL,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT kredo_daily_question_sets_five_questions
    CHECK (pg_catalog.cardinality(question_indices) = 5)
);

ALTER TABLE public.kredo_daily_question_sets ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.kredo_daily_question_sets FROM PUBLIC, anon, authenticated;

-- Static theme mapping for the original 28 questions matches the existing game rules.
-- New questions use the same single-Credo grouping rules as the former client loader.
CREATE OR REPLACE FUNCTION public.kredo_ensure_daily_question_set(p_quest_date date)
RETURNS integer[]
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_indices integer[];
  v_candidate integer[];
  v_previous_indices integer[];
BEGIN
  IF p_quest_date IS NULL THEN
    RAISE EXCEPTION 'invalid_quest_date' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('kredo_daily_question_sets'),
    pg_catalog.hashtext(p_quest_date::text)
  );

  SELECT s.question_indices
    INTO v_indices
    FROM public.kredo_daily_question_sets s
   WHERE s.quest_date = p_quest_date;

  IF FOUND THEN
    RETURN v_indices;
  END IF;

  SELECT s.question_indices
    INTO v_previous_indices
    FROM public.kredo_daily_question_sets s
   WHERE s.quest_date = p_quest_date - 1;

  WITH RECURSIVE eligible AS (
    SELECT
      q.game_index,
      CASE
        -- Original questions use the legacy correct-option key transformed back
        -- into the answer position shown in the public UI.
        WHEN q.game_index IN (0,5,9,11,19,27) THEN
          CASE k.correct_option WHEN 0 THEN 0 WHEN 1 THEN 1 WHEN 2 THEN 3 WHEN 3 THEN 2 END
        WHEN q.game_index IN (1,7,18,26) THEN
          CASE k.correct_option WHEN 0 THEN 2 WHEN 1 THEN 1 WHEN 2 THEN 0 WHEN 3 THEN 3 END
        WHEN q.game_index IN (2,12) THEN
          CASE k.correct_option WHEN 0 THEN 0 WHEN 1 THEN 2 WHEN 2 THEN 1 WHEN 3 THEN 3 END
        WHEN q.game_index < 28 THEN k.correct_option
        -- Admin-added questions keep the explicit balancing metadata.
        ELSE q.balance_key::integer
      END AS balance_key,
      CASE
        WHEN q.game_index IN (0,4,7,8) THEN 1
        WHEN q.game_index IN (1,14,19) THEN 2
        WHEN q.game_index IN (2,12,15,20,23,24) THEN 3
        WHEN q.game_index IN (3,5,6,9,10,21) THEN 4
        WHEN q.game_index IN (11,13,16,22,25,26,27) THEN 5
        WHEN q.game_index IN (17,18) THEN 6
        WHEN COALESCE(pg_catalog.array_length(q.credo_items,1),0)=1
             AND q.credo_items[1]='顧客本位' THEN 2
        WHEN COALESCE(pg_catalog.array_length(q.credo_items,1),0)=1
             AND q.credo_items[1]='社員重視' THEN 3
        WHEN COALESCE(pg_catalog.array_length(q.credo_items,1),0)=1
             AND q.credo_items[1]='独自能力' THEN 4
        WHEN COALESCE(pg_catalog.array_length(q.credo_items,1),0)=1
             AND q.credo_items[1]='社会との調和' THEN 1
        ELSE 6
      END AS theme_order
    FROM public.kredo_questions q
    JOIN public.kredo_quest_answer_keys k
      ON k.question_index = q.game_index
    WHERE q.is_active IS TRUE
      AND q.game_index >= 0
      AND q.balance_key BETWEEN 0 AND 3
      AND pg_catalog.jsonb_typeof(q.choices) = 'array'
      AND pg_catalog.jsonb_array_length(q.choices) = 4
      AND NOT EXISTS (
        SELECT 1
          FROM pg_catalog.jsonb_array_elements_text(q.choices) AS c(choice_text)
         WHERE pg_catalog.btrim(c.choice_text) = ''
      )
  ),
  picks(question_indices,last_theme,balance_keys) AS (
    SELECT
      ARRAY[e.game_index]::integer[],
      e.theme_order,
      ARRAY[e.balance_key]::integer[]
    FROM eligible e
    UNION ALL
    SELECT
      p.question_indices || e.game_index,
      e.theme_order,
      p.balance_keys || e.balance_key
    FROM picks p
    JOIN eligible e
      ON e.theme_order > p.last_theme
    WHERE pg_catalog.cardinality(p.question_indices) < 5
  ),
  valid AS (
    SELECT p.question_indices
      FROM picks p
     WHERE pg_catalog.cardinality(p.question_indices) = 5
       AND p.balance_keys @> ARRAY[0]::integer[]
       AND p.balance_keys @> ARRAY[1]::integer[]
       AND p.balance_keys @> ARRAY[2]::integer[]
       AND p.balance_keys @> ARRAY[3]::integer[]
       AND (
         SELECT pg_catalog.count(*)
           FROM pg_catalog.unnest(p.balance_keys) AS b(value)
          WHERE b.value = 1
       ) = 1
  )
  SELECT v.question_indices
    INTO v_candidate
    FROM valid v
   ORDER BY
     CASE
       WHEN v.question_indices && COALESCE(v_previous_indices, ARRAY[]::integer[])
       THEN 1 ELSE 0
     END,
     pg_catalog.md5(p_quest_date::text || ':' || pg_catalog.array_to_string(v.question_indices, ','))
   LIMIT 1;

  IF v_candidate IS NULL THEN
    RAISE EXCEPTION 'question_set_unavailable' USING ERRCODE = 'P0001';
  END IF;

  -- Stable daily order, shared by every player.
  SELECT pg_catalog.array_agg(
           u.question_index
           ORDER BY pg_catalog.md5(p_quest_date::text || ':order:' || u.question_index::text)
         )
    INTO v_indices
    FROM pg_catalog.unnest(v_candidate) AS u(question_index);

  INSERT INTO public.kredo_daily_question_sets (quest_date, question_indices)
  VALUES (p_quest_date, v_indices)
  ON CONFLICT (quest_date) DO NOTHING;

  SELECT s.question_indices
    INTO v_indices
    FROM public.kredo_daily_question_sets s
   WHERE s.quest_date = p_quest_date;

  RETURN v_indices;
END;
$function$;

-- Preserve the previously issued common daily sets. On transition days where
-- multiple clients generated different sets, prefer a saved set that does not
-- overlap the selected set from the previous day; otherwise use the most common.
-- Days with no saved session are generated in chronological order by the helper.
DO $backfill$
DECLARE
  v_date date := DATE '2026-11-17';
  v_today date := (pg_catalog.now() AT TIME ZONE 'Asia/Tokyo')::date;
  v_previous_indices integer[];
  v_recorded_indices integer[];
BEGIN
  WHILE v_date <= v_today LOOP
    SELECT s.question_indices
      INTO v_previous_indices
      FROM public.kredo_daily_question_sets s
     WHERE s.quest_date = v_date - 1;

    SELECT candidate.question_indices
      INTO v_recorded_indices
      FROM (
        SELECT s.question_indices, pg_catalog.count(*) AS session_count
          FROM public.kredo_quest_sessions s
         WHERE s.quest_date = v_date
         GROUP BY s.question_indices
      ) candidate
     ORDER BY
       CASE
         WHEN v_previous_indices IS NOT NULL
          AND candidate.question_indices && v_previous_indices
         THEN 1 ELSE 0
       END,
       candidate.session_count DESC,
       candidate.question_indices::text
     LIMIT 1;

    IF v_recorded_indices IS NOT NULL THEN
      INSERT INTO public.kredo_daily_question_sets (quest_date, question_indices)
      VALUES (v_date, v_recorded_indices)
      ON CONFLICT (quest_date) DO NOTHING;
    END IF;

    PERFORM public.kredo_ensure_daily_question_set(v_date);
    v_date := v_date + 1;
  END LOOP;
END;
$backfill$;

REVOKE ALL ON FUNCTION public.kredo_ensure_daily_question_set(date) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.kredo_get_daily_quest_question_indices()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_quest_date date := (pg_catalog.now() AT TIME ZONE 'Asia/Tokyo')::date;
  v_indices integer[];
BEGIN
  v_indices := public.kredo_ensure_daily_question_set(v_quest_date);
  RETURN pg_catalog.jsonb_build_object(
    'quest_date', v_quest_date::text,
    'question_indices', pg_catalog.to_jsonb(v_indices)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_get_daily_quest_question_indices() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.kredo_get_daily_quest_question_indices() TO anon, authenticated;

-- The old parameters remain optional for compatibility with cached clients.
-- Supplied question indices are deliberately ignored; the server selects the set.
CREATE OR REPLACE FUNCTION public.kredo_start_or_resume_quest(
  p_quest_date date DEFAULT NULL,
  p_question_indices integer[] DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_today date := (pg_catalog.now() AT TIME ZONE 'Asia/Tokyo')::date;
  v_indices integer[];
  v_attempt public.quiz_attempts%rowtype;
  v_payload jsonb;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'login_required' USING ERRCODE = '42501';
  END IF;

  IF p_quest_date IS NOT NULL AND p_quest_date IS DISTINCT FROM v_today THEN
    RAISE EXCEPTION 'invalid_quest_date' USING ERRCODE = '22023';
  END IF;

  v_payload := public.kredo_quest_session_payload(v_user_id, v_today);
  IF v_payload IS NOT NULL THEN
    RETURN v_payload || pg_catalog.jsonb_build_object('quest_date', v_today::text);
  END IF;

  v_indices := public.kredo_ensure_daily_question_set(v_today);

  SELECT *
    INTO v_attempt
    FROM public.quiz_attempts q
   WHERE q.user_id = v_user_id
     AND q.quest_date = v_today;

  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'status', 'completed',
      'quest_date', v_today::text,
      'question_indices', pg_catalog.to_jsonb(v_indices),
      'current_question', 5,
      'answers', '{}'::jsonb,
      'correct_count', COALESCE(v_attempt.correct_count, 0),
      'combo', 0,
      'max_combo', 0,
      'boss_done', COALESCE(v_attempt.boss_cleared, false),
      'boss_attempts', 0,
      'last_boss_option', CASE WHEN v_attempt.boss_cleared THEN 1 ELSE NULL END,
      'points_awarded', COALESCE(v_attempt.points, 0),
      'guest_practice_complete', false
    );
  END IF;

  INSERT INTO public.kredo_quest_sessions (user_id, quest_date, question_indices)
  VALUES (v_user_id, v_today, v_indices)
  ON CONFLICT (user_id, quest_date) DO NOTHING;

  v_payload := public.kredo_quest_session_payload(v_user_id, v_today);
  IF v_payload IS NULL THEN
    RAISE EXCEPTION 'quest_session_unavailable' USING ERRCODE = 'P0001';
  END IF;

  RETURN v_payload || pg_catalog.jsonb_build_object('quest_date', v_today::text);
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_start_or_resume_quest(date, integer[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.kredo_start_or_resume_quest(date, integer[]) TO authenticated;

CREATE OR REPLACE FUNCTION public.kredo_submit_quest_answer(
  p_quest_date date,
  p_question_number integer,
  p_selected_option integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.kredo_quest_sessions%rowtype;
  v_correct_option integer;
  v_is_correct boolean;
  v_key text;
  v_today date := (pg_catalog.now() AT TIME ZONE 'Asia/Tokyo')::date;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'login_required' USING ERRCODE = '42501';
  END IF;
  IF p_quest_date IS DISTINCT FROM v_today THEN
    RAISE EXCEPTION 'invalid_quest_date' USING ERRCODE = '22023';
  END IF;
  IF p_question_number IS NULL OR p_question_number NOT BETWEEN 0 AND 4
     OR p_selected_option IS NULL OR p_selected_option NOT BETWEEN 0 AND 3 THEN
    RAISE EXCEPTION 'invalid_answer' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_session
    FROM public.kredo_quest_sessions
   WHERE user_id = v_user_id AND quest_date = p_quest_date
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'quest_session_not_found' USING ERRCODE = 'P0002'; END IF;
  IF v_session.status = 'completed' THEN RAISE EXCEPTION 'quest_already_completed' USING ERRCODE = 'P0001'; END IF;
  IF v_session.current_question <> p_question_number THEN
    RAISE EXCEPTION 'invalid_question_position' USING ERRCODE = '22023';
  END IF;

  v_key := p_question_number::text;
  IF v_session.answers ? v_key THEN
    RETURN public.kredo_quest_session_payload(v_user_id, p_quest_date);
  END IF;

  SELECT k.correct_option INTO v_correct_option
    FROM public.kredo_quest_answer_keys k
   WHERE k.question_index = v_session.question_indices[p_question_number + 1];
  IF NOT FOUND THEN RAISE EXCEPTION 'question_key_not_found' USING ERRCODE = 'P0002'; END IF;

  v_is_correct := (p_selected_option = v_correct_option);

  UPDATE public.kredo_quest_sessions
     SET answers = pg_catalog.jsonb_set(
           COALESCE(answers, '{}'::jsonb),
           ARRAY[v_key],
           pg_catalog.jsonb_build_object(
             'selected',p_selected_option,
             'correct',v_is_correct,
             'correct_option',v_correct_option
           ),
           true
         ),
         correct_count = correct_count + CASE WHEN v_is_correct THEN 1 ELSE 0 END,
         combo = CASE WHEN v_is_correct THEN combo + 1 ELSE 0 END,
         max_combo = GREATEST(max_combo, CASE WHEN v_is_correct THEN combo + 1 ELSE 0 END),
         updated_at = pg_catalog.now()
   WHERE user_id = v_user_id AND quest_date = p_quest_date;

  RETURN public.kredo_quest_session_payload(v_user_id, p_quest_date);
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_submit_quest_answer(date, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.kredo_submit_quest_answer(date, integer, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.kredo_submit_quest_boss_answer(
  p_quest_date date,
  p_selected_option integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.kredo_quest_sessions%rowtype;
  v_correct_option integer;
  v_is_correct boolean;
  v_today date := (pg_catalog.now() AT TIME ZONE 'Asia/Tokyo')::date;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'login_required' USING ERRCODE = '42501'; END IF;
  IF p_quest_date IS DISTINCT FROM v_today THEN
    RAISE EXCEPTION 'invalid_quest_date' USING ERRCODE = '22023';
  END IF;
  IF p_selected_option IS NULL OR p_selected_option NOT BETWEEN 0 AND 3 THEN
    RAISE EXCEPTION 'invalid_boss_answer' USING ERRCODE = '22023';
  END IF;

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
         updated_at = pg_catalog.now()
   WHERE user_id = v_user_id AND quest_date = p_quest_date;

  RETURN public.kredo_quest_session_payload(v_user_id, p_quest_date);
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_submit_quest_boss_answer(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.kredo_submit_quest_boss_answer(date, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.kredo_advance_quest_session(
  p_quest_date date,
  p_question_number integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_session public.kredo_quest_sessions%rowtype;
  v_today date := (pg_catalog.now() AT TIME ZONE 'Asia/Tokyo')::date;
BEGIN
  IF v_user_id IS NULL THEN RAISE EXCEPTION 'login_required' USING ERRCODE = '42501'; END IF;
  IF p_quest_date IS DISTINCT FROM v_today THEN
    RAISE EXCEPTION 'invalid_quest_date' USING ERRCODE = '22023';
  END IF;
  IF p_question_number IS NULL OR p_question_number NOT BETWEEN 0 AND 4 THEN
    RAISE EXCEPTION 'invalid_question_position' USING ERRCODE = '22023';
  END IF;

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
         updated_at = pg_catalog.now()
   WHERE user_id = v_user_id AND quest_date = p_quest_date;

  RETURN public.kredo_quest_session_payload(v_user_id, p_quest_date);
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_advance_quest_session(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.kredo_advance_quest_session(date, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.kredo_complete_quest_session(p_quest_date date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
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
  v_today date := (pg_catalog.now() AT TIME ZONE 'Asia/Tokyo')::date;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'login_required' USING ERRCODE = '42501';
  END IF;
  IF p_quest_date IS DISTINCT FROM v_today THEN
    RAISE EXCEPTION 'invalid_quest_date' USING ERRCODE = '22023';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.kredo_point_bonus_exceptions e
    WHERE e.closed_wednesday = p_quest_date
  ) INTO v_is_closed_day;

  SELECT e.reason
    INTO v_reason
    FROM public.kredo_point_bonus_exceptions e
   WHERE e.makeup_date = p_quest_date
   LIMIT 1;

  v_is_makeup_day := FOUND;
  v_is_bonus_day :=
    v_is_makeup_day
    OR (EXTRACT(ISODOW FROM p_quest_date) = 3 AND NOT v_is_closed_day);
  v_bonus_multiplier := CASE WHEN v_is_bonus_day THEN 2 ELSE 1 END;

  SELECT * INTO v_session
    FROM public.kredo_quest_sessions
   WHERE user_id = v_user_id AND quest_date = p_quest_date
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'quest_session_not_found' USING ERRCODE = 'P0002';
  END IF;

  IF v_session.status = 'completed' THEN
    SELECT COALESCE(p.total_points, 0) INTO v_total_points
      FROM public.profiles p WHERE p.id = v_user_id;
    RETURN pg_catalog.jsonb_build_object(
      'recorded', false, 'already_completed', true,
      'points', v_session.points_awarded, 'total_points', COALESCE(v_total_points, 0),
      'correct_count', v_session.correct_count, 'total_questions', 6,
      'boss_cleared', v_session.boss_done, 'status', 'completed',
      'is_bonus_day', v_is_bonus_day,
      'is_makeup_day', v_is_makeup_day,
      'bonus_multiplier', v_bonus_multiplier
    );
  END IF;

  IF v_session.current_question <> 5 OR NOT v_session.boss_done
     OR NOT (v_session.answers ? '0')
     OR NOT (v_session.answers ? '1')
     OR NOT (v_session.answers ? '2')
     OR NOT (v_session.answers ? '3')
     OR NOT (v_session.answers ? '4') THEN
    RAISE EXCEPTION 'quest_not_complete' USING ERRCODE = 'P0001';
  END IF;

  v_base_earned := 10 + (v_session.correct_count * 2) + 5;
  v_earned := v_base_earned * v_bonus_multiplier;

  INSERT INTO public.quiz_attempts (
    user_id, quest_date, correct_count, total_questions, boss_cleared, points
  ) VALUES (
    v_user_id, p_quest_date, v_session.correct_count, 6, true, v_earned
  )
  ON CONFLICT (user_id, quest_date) DO NOTHING
  RETURNING id INTO v_attempt_id;

  IF v_attempt_id IS NULL THEN
    SELECT q.points INTO v_existing_points
      FROM public.quiz_attempts q
     WHERE q.user_id = v_user_id AND q.quest_date = p_quest_date;
    v_earned := COALESCE(v_existing_points, 0);
    v_recorded := false;
  ELSE
    SELECT COALESCE(u.raw_user_meta_data->>'display_name', 'プレイヤー')
      INTO v_display_name
      FROM auth.users u WHERE u.id = v_user_id;

    INSERT INTO public.profiles (id, display_name, total_points)
    VALUES (v_user_id, COALESCE(v_display_name, 'プレイヤー'), v_earned)
    ON CONFLICT (id) DO UPDATE
      SET total_points = COALESCE(public.profiles.total_points, 0) + EXCLUDED.total_points,
          updated_at = pg_catalog.now();

    v_recorded := true;
  END IF;

  UPDATE public.kredo_quest_sessions
     SET status = 'completed',
         points_awarded = v_earned,
         completed_at = pg_catalog.now(),
         updated_at = pg_catalog.now()
   WHERE user_id = v_user_id AND quest_date = p_quest_date;

  SELECT COALESCE(p.total_points, 0) INTO v_total_points
    FROM public.profiles p WHERE p.id = v_user_id;

  RETURN pg_catalog.jsonb_build_object(
    'recorded', v_recorded, 'already_completed', NOT v_recorded,
    'points', v_earned, 'base_points', v_base_earned,
    'bonus_multiplier', CASE WHEN v_recorded THEN v_bonus_multiplier ELSE 1 END,
    'is_bonus_day', (v_recorded AND v_is_bonus_day),
    'is_makeup_day', (v_recorded AND v_is_makeup_day),
    'bonus_reason', CASE WHEN v_recorded AND v_is_makeup_day THEN v_reason ELSE NULL END,
    'total_points', COALESCE(v_total_points, 0),
    'correct_count', v_session.correct_count, 'total_questions', 6,
    'boss_cleared', true, 'status', 'completed'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.kredo_complete_quest_session(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.kredo_complete_quest_session(date) TO authenticated;


-- Future-dated legacy rows must not inflate the current monthly leaderboard.
CREATE OR REPLACE FUNCTION public.kredo_monthly_leaderboard()
RETURNS TABLE(user_id uuid, display_name text, avatar_url text, monthly_points bigint)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  WITH bounds AS (
    SELECT
      date_trunc('month', timezone('Asia/Tokyo', now()))::date AS month_start,
      (now() AT TIME ZONE 'Asia/Tokyo')::date AS today_jst
  ),
  earned_points AS (
    SELECT qa.user_id, COALESCE(qa.points, 0)::bigint AS points
      FROM public.quiz_attempts AS qa
      CROSS JOIN bounds AS b
     WHERE qa.quest_date >= b.month_start
       AND qa.quest_date <= b.today_jst

    UNION ALL

    SELECT lb.user_id, COALESCE(lb.points, 0)::bigint AS points
      FROM private.kredo_daily_login_bonuses AS lb
      CROSS JOIN bounds AS b
     WHERE lb.bonus_date >= b.month_start
       AND lb.bonus_date <= b.today_jst

    UNION ALL

    SELECT pa.user_id, COALESCE(pa.points_added, 0)::bigint AS points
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
    CASE WHEN auth.uid() = t.user_id THEN t.user_id ELSE NULL::uuid END AS user_id,
    p.display_name,
    p.avatar_url,
    t.monthly_points
    FROM totals AS t
    JOIN public.profiles AS p ON p.id = t.user_id
   ORDER BY t.monthly_points DESC, COALESCE(p.display_name, '') ASC, t.user_id
   LIMIT 50;
$function$;

COMMIT;
