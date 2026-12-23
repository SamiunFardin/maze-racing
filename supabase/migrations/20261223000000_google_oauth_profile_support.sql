BEGIN;

ALTER TABLE public.player_profiles ENABLE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'player_profiles'
      AND policyname = 'Players may insert their own profile'
  ) THEN
    CREATE POLICY "Players may insert their own profile"
      ON public.player_profiles
      FOR INSERT
      TO authenticated
      WITH CHECK (auth.uid() = user_id);
  END IF;
END $$;

COMMIT;
