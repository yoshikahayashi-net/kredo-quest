-- Runtime assertions against the disposable PostgreSQL instance only.
DO $tests$
DECLARE
  v_uid uuid := '00000000-0000-0000-0000-000000000001';
  v_today date := (timezone('Asia/Tokyo', now()))::date;
  v_payload jsonb;
  v_result jsonb;
  v_old_payload jsonb;
  v_indices integer[];
  v_option integer;
  v_points integer;
  v_total integer;
  v_attempt_count integer;
  v_position_count integer;
  v_b_count integer;
  v_group_count integer;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', v_uid::text, true);

  v_payload := public.kredo_get_daily_quest_question_indices();
  v_today := (v_payload ->> 'quest_date')::date;
  SELECT array_agg(x.value::integer ORDER BY x.ordinality)
    INTO v_indices
    FROM jsonb_array_elements_text(v_payload -> 'question_indices')
         WITH ORDINALITY AS x(value, ordinality);

  IF cardinality(v_indices) <> 5 OR (SELECT count(DISTINCT x) FROM unnest(v_indices) u(x)) <> 5 THEN
    RAISE EXCEPTION 'daily_question_set_must_have_5_distinct_indices';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_indices) x WHERE x = ANY(ARRAY[24,17,0,1,21])) THEN
    RAISE EXCEPTION 'daily_question_set_repeats_previous_day';
  END IF;

  SELECT count(DISTINCT CASE
    WHEN q.game_index IN (0,4,7,8) THEN 1
    WHEN q.game_index IN (1,14,19) THEN 2
    WHEN q.game_index IN (2,12,15,20,23,24) THEN 3
    WHEN q.game_index IN (3,5,6,9,10,21) THEN 4
    WHEN q.game_index IN (11,13,16,22,25,26,27) THEN 5
    WHEN q.game_index IN (17,18) THEN 6
    ELSE 0 END)
    INTO v_group_count
    FROM unnest(v_indices) picked(idx)
    JOIN public.kredo_questions q ON q.game_index = picked.idx;
  IF v_group_count <> 5 THEN
    RAISE EXCEPTION 'daily_question_set_must_cover_5_groups';
  END IF;

  SELECT count(DISTINCT visible_option), count(*) FILTER (WHERE visible_option = 1)
    INTO v_position_count, v_b_count
    FROM (
      SELECT CASE
        WHEN q.game_index IN (0,5,9,11,19,27) THEN CASE k.correct_option WHEN 0 THEN 0 WHEN 1 THEN 1 WHEN 2 THEN 3 WHEN 3 THEN 2 END
        WHEN q.game_index IN (1,7,18,26) THEN CASE k.correct_option WHEN 0 THEN 2 WHEN 1 THEN 1 WHEN 2 THEN 0 WHEN 3 THEN 3 END
        WHEN q.game_index IN (2,12) THEN CASE k.correct_option WHEN 0 THEN 0 WHEN 1 THEN 2 WHEN 2 THEN 1 WHEN 3 THEN 3 END
        ELSE k.correct_option END AS visible_option
      FROM unnest(v_indices) picked(idx)
      JOIN public.kredo_quest_answer_keys k ON k.question_index = picked.idx
      JOIN public.kredo_questions q ON q.game_index = picked.idx
    ) mapped;
  IF v_position_count <> 4 OR v_b_count <> 1 THEN
    RAISE EXCEPTION 'daily_question_set_answer_positions_not_balanced';
  END IF;

  IF (SELECT count(*) FROM private.kredo_daily_question_sets WHERE quest_date = v_today AND question_indices = v_indices) <> 1 THEN
    RAISE EXCEPTION 'daily_question_set_not_persisted_once';
  END IF;

  v_payload := public.kredo_start_or_resume_quest();
  IF (v_payload ->> 'quest_date')::date <> v_today THEN
    RAISE EXCEPTION 'start_rpc_did_not_use_server_date';
  END IF;
  IF v_payload ->> 'status' <> 'in_progress' THEN
    RAISE EXCEPTION 'new_session_not_started';
  END IF;

  SELECT array_agg(x.value::integer ORDER BY x.ordinality)
    INTO v_indices
    FROM jsonb_array_elements_text(v_payload -> 'question_indices')
         WITH ORDINALITY AS x(value, ordinality);

  FOR i IN 0..4 LOOP
    SELECT correct_option INTO v_option
      FROM public.kredo_quest_answer_keys
      WHERE question_index = v_indices[i + 1];
    PERFORM public.kredo_submit_quest_answer(v_today, i, v_option);
    PERFORM public.kredo_advance_quest_session(v_today, i);
  END LOOP;

  SELECT correct_option INTO v_option FROM public.kredo_quest_answer_keys WHERE question_index = -1;
  PERFORM public.kredo_submit_quest_boss_answer(v_today, v_option);
  v_result := public.kredo_complete_quest_session(v_today);

  IF coalesce((v_result ->> 'recorded')::boolean, false) IS NOT TRUE
     OR coalesce((v_result ->> 'correct_count')::integer, -1) <> 5
     OR coalesce((v_result ->> 'boss_cleared')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'quest_completion_result_invalid: %', v_result;
  END IF;

  v_points := (v_result ->> 'points')::integer;
  IF v_points <> 25 * (v_result ->> 'bonus_multiplier')::integer THEN
    RAISE EXCEPTION 'quest_points_total_invalid: %', v_result;
  END IF;

  SELECT count(*), max(points)
    INTO v_attempt_count, v_total
    FROM public.quiz_attempts
    WHERE user_id = v_uid AND quest_date = v_today;
  IF v_attempt_count <> 1 OR v_total <> v_points THEN
    RAISE EXCEPTION 'quiz_attempt_not_recorded_once';
  END IF;

  IF (SELECT total_points FROM public.profiles WHERE id = v_uid) <> v_points THEN
    RAISE EXCEPTION 'profile_balance_does_not_match_attempt';
  END IF;

  v_result := public.kredo_complete_quest_session(v_today);
  IF coalesce((v_result ->> 'already_completed')::boolean, false) IS NOT TRUE
     OR (SELECT total_points FROM public.profiles WHERE id = v_uid) <> v_points THEN
    RAISE EXCEPTION 'duplicate_completion_awarded_extra_points';
  END IF;

  v_old_payload := public.kredo_start_or_resume_quest(v_today - 1, ARRAY[999,998,997,996,995]);
  IF (v_old_payload ->> 'quest_date')::date <> v_today
     OR v_old_payload ->> 'status' <> 'completed' THEN
    RAISE EXCEPTION 'legacy_start_rpc_did_not_ignore_client_date_and_indices';
  END IF;

  IF has_table_privilege('anon', 'public.profiles', 'SELECT')
     OR has_column_privilege('anon', 'public.profiles', 'display_name', 'SELECT') THEN
    RAISE EXCEPTION 'anon_can_still_select_profiles';
  END IF;
  IF has_function_privilege('anon', 'public.kredo_start_or_resume_quest()', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.kredo_start_or_resume_quest()', 'EXECUTE')
     OR NOT has_function_privilege('anon', 'public.kredo_get_daily_quest_question_indices()', 'EXECUTE') THEN
    RAISE EXCEPTION 'rpc_execute_grants_invalid';
  END IF;

  BEGIN
    PERFORM public.kredo_submit_quest_answer(v_today - 1, 0, 0);
    RAISE EXCEPTION 'submit_date_guard_not_enforced';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM public.kredo_advance_quest_session(v_today - 1, 0);
    RAISE EXCEPTION 'advance_date_guard_not_enforced';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM public.kredo_submit_quest_boss_answer(v_today - 1, 0);
    RAISE EXCEPTION 'boss_date_guard_not_enforced';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM public.kredo_complete_quest_session(v_today - 1);
    RAISE EXCEPTION 'complete_date_guard_not_enforced';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;

  IF (SELECT count(*) FROM public.kredo_monthly_leaderboard() WHERE user_id = v_uid) <> 1
     OR (SELECT count(*) FROM public.kredo_monthly_leaderboard() WHERE user_id IS NULL) <> 1 THEN
    RAISE EXCEPTION 'monthly_leaderboard_privacy_or_points_failed';
  END IF;
END;
$tests$;

-- Verify owner-only direct profile reads actually filter by auth.uid().
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
DO $rls$
DECLARE
  visible_profiles integer;
BEGIN
  SELECT count(*) INTO visible_profiles FROM public.profiles;
  IF visible_profiles <> 1 THEN
    RAISE EXCEPTION 'profiles_select_own_policy_failed: visible=%', visible_profiles;
  END IF;
END;
$rls$;
RESET ROLE;

-- Verify the compatibility RPC is callable by authenticated clients and does not accept client-supplied dates.
SET ROLE authenticated;
SET request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
DO $compat$
DECLARE
  payload jsonb;
  today_jst date := (timezone('Asia/Tokyo', now()))::date;
BEGIN
  payload := public.kredo_start_or_resume_quest(today_jst - 1, ARRAY[9,8,7,6,5]);
  IF (payload ->> 'quest_date')::date <> today_jst THEN
    RAISE EXCEPTION 'authenticated_legacy_rpc_call_failed';
  END IF;
END;
$compat$;
RESET ROLE;

SELECT 'PASS: SQL migration compiled; daily set, date guards, server scoring, duplicate protection, RPC grants, profile RLS, and leaderboard privacy were validated.' AS test_result;
