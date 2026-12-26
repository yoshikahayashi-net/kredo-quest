-- Kredo Quest: restrict direct profile reads.
-- Ranking remains available through the dedicated kredo_monthly_leaderboard RPC.
-- Apply only after validating on an isolated Supabase branch.

BEGIN;

DROP POLICY IF EXISTS profiles_select_public ON public.profiles;
DROP POLICY IF EXISTS profiles_select_own ON public.profiles;

CREATE POLICY profiles_select_own
  ON public.profiles
  FOR SELECT
  TO authenticated
  USING (auth.uid() = id);

-- Anonymous clients do not need direct profile-table access.
-- Existing column-level grants must be revoked explicitly as well.
REVOKE SELECT ON TABLE public.profiles FROM anon;
REVOKE SELECT (id, display_name, total_points, updated_at)
  ON TABLE public.profiles
  FROM anon;

COMMIT;
