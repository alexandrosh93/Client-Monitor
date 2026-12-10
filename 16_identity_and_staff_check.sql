-- Identity hardening (applied 2026-12-09). Safe to run again.
--
-- 1) Usernames / full names live in app_metadata (only admins can change it via
--    the admin-users edge function). user_metadata can be edited by the user
--    themselves, so it is never used for identity any more.
-- 2) "Who did this" (audit log, task creator, project history, deleted items)
--    is filled in by the database from the signed-in account, not by the app.
-- 3) Every table also checks the CURRENT account in auth.users, so a deleted,
--    banned or demoted user loses access immediately (not when their token expires).
-- 4) Old admin_* SQL functions (replaced by the admin-users edge function) are dropped.

CREATE SCHEMA IF NOT EXISTS client_monitor_private;
GRANT USAGE ON SCHEMA client_monitor_private TO authenticated;


-- 1) one-time copy of username / full_name into app_metadata
UPDATE auth.users
SET raw_app_meta_data = COALESCE(raw_app_meta_data, '{}'::jsonb)
  || jsonb_build_object(
       'username',  COALESCE(NULLIF(raw_app_meta_data->>'username', ''), NULLIF(raw_user_meta_data->>'username', ''), split_part(email::text, '@', 1)),
       'full_name', COALESCE(NULLIF(raw_app_meta_data->>'full_name', ''), raw_user_meta_data->>'full_name', ''))
WHERE NOT (COALESCE(raw_app_meta_data, '{}'::jsonb) ? 'username');

-- current account checks ------------------------------------------------------
CREATE OR REPLACE FUNCTION client_monitor_private.actor()
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT COALESCE(
    (SELECT left(COALESCE(NULLIF(u.raw_app_meta_data->>'username', ''), split_part(u.email::text, '@', 1)), 100)
       FROM auth.users u WHERE u.id = auth.uid()),
    'system');
$$;
REVOKE ALL ON FUNCTION client_monitor_private.actor() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION client_monitor_private.actor() TO authenticated;

CREATE OR REPLACE FUNCTION client_monitor_private.is_staff()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM auth.users u
    WHERE u.id = auth.uid()
      AND u.raw_app_meta_data->>'role' IN ('user', 'admin')
      AND u.deleted_at IS NULL
      AND (u.banned_until IS NULL OR u.banned_until < now())
      AND COALESCE(u.is_anonymous, false) = false);
$$;
REVOKE ALL ON FUNCTION client_monitor_private.is_staff() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION client_monitor_private.is_staff() TO authenticated;

-- restrictive staff-only policy on every app table (token check + live account check)
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['clients','implementors','modules','tasks','audit_log','client_projects','client_project_history','deleted_items'] LOOP
    EXECUTE format('DROP POLICY IF EXISTS client_monitor_staff_only ON public.%I', t);
    EXECUTE format($p$CREATE POLICY client_monitor_staff_only ON public.%I AS RESTRICTIVE FOR ALL TO authenticated
      USING ((SELECT ((auth.jwt() -> 'app_metadata' ->> 'role') = ANY (ARRAY['user','admin']))
                     AND COALESCE(auth.jwt() ->> 'is_anonymous', 'false') = 'false')
             AND (SELECT client_monitor_private.is_staff()))
      WITH CHECK ((SELECT ((auth.jwt() -> 'app_metadata' ->> 'role') = ANY (ARRAY['user','admin']))
                     AND COALESCE(auth.jwt() ->> 'is_anonymous', 'false') = 'false')
             AND (SELECT client_monitor_private.is_staff()))$p$, t);
  END LOOP;
END $$;

-- audit log: insert + read only (never update/delete)
DROP POLICY IF EXISTS auth_audit_log ON public.audit_log;
DROP POLICY IF EXISTS auth_audit_insert ON public.audit_log;
DROP POLICY IF EXISTS auth_audit_select ON public.audit_log;
CREATE POLICY auth_audit_insert ON public.audit_log FOR INSERT TO authenticated WITH CHECK (true);
CREATE POLICY auth_audit_select ON public.audit_log FOR SELECT TO authenticated USING (true);
REVOKE UPDATE, DELETE, TRUNCATE ON public.audit_log FROM authenticated;

-- 2) server-side "who" -----------------------------------------------------------
-- Only overrides rows written by signed-in users; restores done by database
-- functions (current_user = owner) keep their original values.
CREATE OR REPLACE FUNCTION public.cm_stamp_actor()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF current_user <> 'authenticated' THEN RETURN NEW; END IF;
  IF TG_TABLE_NAME = 'audit_log' THEN
    NEW."user" := client_monitor_private.actor();
    NEW.ts := now();
    NEW.action := left(COALESCE(NEW.action, ''), 40);
    NEW.target := left(COALESCE(NEW.target, ''), 300);
    NEW.detail := left(COALESCE(NEW.detail, ''), 2000);
  ELSIF TG_TABLE_NAME = 'tasks' THEN
    IF TG_OP = 'INSERT' THEN NEW.created_by := client_monitor_private.actor();
    ELSE NEW.created_by := OLD.created_by; END IF;
  ELSIF TG_TABLE_NAME = 'client_project_history' THEN
    NEW.user_name := client_monitor_private.actor();
  ELSIF TG_TABLE_NAME = 'client_projects' THEN
    IF TG_OP = 'INSERT' THEN NEW.created_by := client_monitor_private.actor();
    ELSE NEW.created_by := OLD.created_by; END IF;
    NEW.updated_by := client_monitor_private.actor();
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.cm_stamp_actor() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS cm_stamp_actor ON public.audit_log;
CREATE TRIGGER cm_stamp_actor BEFORE INSERT ON public.audit_log FOR EACH ROW EXECUTE FUNCTION public.cm_stamp_actor();
DROP TRIGGER IF EXISTS cm_stamp_actor ON public.tasks;
CREATE TRIGGER cm_stamp_actor BEFORE INSERT OR UPDATE ON public.tasks FOR EACH ROW EXECUTE FUNCTION public.cm_stamp_actor();
DROP TRIGGER IF EXISTS cm_stamp_actor ON public.client_project_history;
CREATE TRIGGER cm_stamp_actor BEFORE INSERT ON public.client_project_history FOR EACH ROW EXECUTE FUNCTION public.cm_stamp_actor();
DROP TRIGGER IF EXISTS cm_stamp_actor ON public.client_projects;
CREATE TRIGGER cm_stamp_actor BEFORE INSERT OR UPDATE ON public.client_projects FOR EACH ROW EXECUTE FUNCTION public.cm_stamp_actor();

-- login lookup and display names read app_metadata
CREATE OR REPLACE FUNCTION public.get_login_email(p_username text)
RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO 'auth', 'public' AS $function$
  SELECT email::text
  FROM auth.users
  WHERE p_username IS NOT NULL
    AND length(p_username) BETWEEN 1 AND 100
    AND position('@' in p_username) = 0
    AND (
      lower(raw_app_meta_data->>'username') = lower(p_username)
      OR lower(email::text) = lower(p_username) || '@avps.local'
    )
  ORDER BY created_at
  LIMIT 1;
$function$;
REVOKE ALL ON FUNCTION public.get_login_email(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_login_email(text) TO anon, authenticated;

CREATE OR REPLACE FUNCTION client_monitor_private.get_display_names()
RETURNS TABLE(username text, full_name text) LANGUAGE sql SECURITY DEFINER SET search_path TO '' AS $function$
  SELECT COALESCE(NULLIF(raw_app_meta_data->>'username', ''), split_part(email::text, '@', 1)),
         COALESCE(raw_app_meta_data->>'full_name', '')
  FROM auth.users
  WHERE COALESCE(raw_app_meta_data->>'full_name', '') <> ''
    AND (SELECT client_monitor_private.is_staff());
$function$;
REVOKE ALL ON FUNCTION client_monitor_private.get_display_names() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION client_monitor_private.get_display_names() TO authenticated;
REVOKE ALL ON FUNCTION public.get_display_names() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_display_names() TO authenticated;

-- 4) old SQL user-admin functions (unused; the admin-users edge function replaces them)
DROP FUNCTION IF EXISTS public.admin_list_users();
DROP FUNCTION IF EXISTS public.admin_set_password(uuid, text);
DROP FUNCTION IF EXISTS public.admin_update_email(uuid, text);
DROP FUNCTION IF EXISTS public.admin_create_user(text, text, text, text, text);
DROP FUNCTION IF EXISTS public.admin_delete_user(uuid);
DROP FUNCTION IF EXISTS public.admin_update_user(uuid, text, text, text, text);

NOTIFY pgrst, 'reload schema';

-- ── Added later (applied 2026-12-10) ───────────────────────────────────────────
-- restore_deleted_item also requires a live staff account (see 15_deleted_items.sql).
DO $$
DECLARE src text;
BEGIN
  SELECT pg_get_functiondef('public.restore_deleted_item(bigint)'::regprocedure) INTO src;
  IF position('client_monitor_private.is_staff()' in src) = 0 THEN
    src := replace(src,
      $a$AND COALESCE(auth.jwt() ->> 'is_anonymous', 'false') = 'false') THEN$a$,
      $b$AND COALESCE(auth.jwt() ->> 'is_anonymous', 'false') = 'false'
          AND client_monitor_private.is_staff()) THEN$b$);
    EXECUTE src;
  END IF;
END $$;

-- Accounts without admin rights cannot delete many clients / implementors / modules in one
-- request (the app only deletes one at a time). Child tables are left out because deleting
-- a client cascades to its tasks and projects.
CREATE OR REPLACE FUNCTION client_monitor_private.limit_bulk_delete()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF current_user = 'authenticated'
     AND COALESCE(auth.jwt() -> 'app_metadata' ->> 'role', '') <> 'admin'
     AND (SELECT count(*) FROM deleted_rows) > 5 THEN
    RAISE EXCEPTION 'Deleting many rows at once needs an administrator.';
  END IF;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION client_monitor_private.limit_bulk_delete() FROM PUBLIC, anon, authenticated;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['clients','implementors','modules'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS cm_limit_bulk_delete ON public.%I', t);
    EXECUTE format('CREATE TRIGGER cm_limit_bulk_delete AFTER DELETE ON public.%I REFERENCING OLD TABLE AS deleted_rows FOR EACH STATEMENT EXECUTE FUNCTION client_monitor_private.limit_bulk_delete()', t);
  END LOOP;
END $$;
