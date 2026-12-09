-- Security hardening (applied 2026-12-09). Safe to run again.

-- 1) Login lookup only resolves a USERNAME to its email (the app sends email
--    addresses straight to sign-in), so it can't be used to test whether an
--    arbitrary email address has an account.
CREATE OR REPLACE FUNCTION public.get_login_email(p_username text)
RETURNS text
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'auth', 'public'
AS $function$
  SELECT email::text
  FROM auth.users
  WHERE p_username IS NOT NULL
    AND length(p_username) BETWEEN 1 AND 100
    AND position('@' in p_username) = 0
    AND (
      lower(raw_user_meta_data->>'username') = lower(p_username)
      OR lower(email::text) = lower(p_username) || '@avps.local'
    )
  ORDER BY created_at
  LIMIT 1;
$function$;
REVOKE ALL ON FUNCTION public.get_login_email(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_login_email(text) TO anon, authenticated;

-- 2) The anonymous (signed-out) role gets no table access at all.
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON TABLES FROM anon;
ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE ALL ON SEQUENCES FROM anon;

-- 3) Signed-in users only need normal row operations.
REVOKE TRUNCATE, TRIGGER, REFERENCES ON ALL TABLES IN SCHEMA public FROM authenticated;

NOTIFY pgrst, 'reload schema';
