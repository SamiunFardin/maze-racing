BEGIN;

CREATE OR REPLACE FUNCTION public.create_turbo_maze_player_profile()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_username text := btrim(NEW.raw_user_meta_data ->> 'username');
  v_provider text := COALESCE(NEW.raw_app_meta_data ->> 'provider', 'email');
BEGIN
  IF v_username IS NULL AND v_provider <> 'email' THEN
    RETURN NEW;
  END IF;

  IF v_username IS NULL
     OR char_length(v_username) NOT BETWEEN 3 AND 14
     OR v_username !~ '^[A-Za-z0-9_]+$' THEN
    RAISE EXCEPTION 'Choose a username with 3-14 letters, numbers, or underscores.';
  END IF;

  INSERT INTO public.player_profiles (user_id, username)
  VALUES (NEW.id, v_username)
  ON CONFLICT (user_id) DO NOTHING;

  RETURN NEW;
END;
$function$;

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
