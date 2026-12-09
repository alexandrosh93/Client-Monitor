-- Recycle bin: every deleted client / implementor / module / comment is kept
-- here and can be restored from the app (Settings → Deleted items).
-- Backups of clients, implementors and modules are written by database
-- triggers, so they are kept however the row is deleted.
-- Safe to run again.

CREATE SCHEMA IF NOT EXISTS client_monitor_private;
GRANT USAGE ON SCHEMA client_monitor_private TO authenticated;


CREATE TABLE IF NOT EXISTS public.deleted_items (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  kind        text NOT NULL CHECK (kind IN ('client','implementor','module','comment')),
  label       text NOT NULL DEFAULT '',
  data        jsonb NOT NULL,
  deleted_by  text NOT NULL DEFAULT '',
  deleted_at  timestamptz NOT NULL DEFAULT now(),
  restored_at timestamptz,
  restored_by text
);
CREATE INDEX IF NOT EXISTS deleted_items_deleted_at_idx ON public.deleted_items (deleted_at DESC);

ALTER TABLE public.deleted_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.deleted_items FROM anon, authenticated;
GRANT SELECT, INSERT ON public.deleted_items TO authenticated;

DROP POLICY IF EXISTS deleted_items_select ON public.deleted_items;
CREATE POLICY deleted_items_select ON public.deleted_items
  FOR SELECT TO authenticated USING (true);
-- The app itself only inserts comment backups; the other kinds come from triggers.
DROP POLICY IF EXISTS deleted_items_insert_comment ON public.deleted_items;
CREATE POLICY deleted_items_insert_comment ON public.deleted_items
  FOR INSERT TO authenticated
  WITH CHECK (kind = 'comment' AND restored_at IS NULL AND restored_by IS NULL);
DROP POLICY IF EXISTS client_monitor_staff_only ON public.deleted_items;
CREATE POLICY client_monitor_staff_only ON public.deleted_items AS RESTRICTIVE
  FOR ALL TO authenticated
  USING ((SELECT ((auth.jwt() -> 'app_metadata' ->> 'role') = ANY (ARRAY['user','admin']))
                 AND COALESCE(auth.jwt() ->> 'is_anonymous', 'false') = 'false'))
  WITH CHECK ((SELECT ((auth.jwt() -> 'app_metadata' ->> 'role') = ANY (ARRAY['user','admin']))
                 AND COALESCE(auth.jwt() ->> 'is_anonymous', 'false') = 'false'));

-- Who is acting: the signed-in account's username from app_metadata (admin-managed),
-- looked up in auth.users so it can't be spoofed by the app.
CREATE OR REPLACE FUNCTION client_monitor_private.actor()
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT COALESCE(
    (SELECT left(COALESCE(NULLIF(u.raw_app_meta_data->>'username', ''), split_part(u.email::text, '@', 1)), 100)
       FROM auth.users u WHERE u.id = auth.uid()),
    'system');
$$;

-- Stamp who/when on rows inserted by the app (comment backups).
CREATE OR REPLACE FUNCTION public.cm_deleted_items_stamp()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  NEW.deleted_by := client_monitor_private.actor();
  NEW.deleted_at := now();
  NEW.label := left(COALESCE(NEW.label, ''), 300);
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS cm_deleted_items_stamp ON public.deleted_items;
CREATE TRIGGER cm_deleted_items_stamp BEFORE INSERT ON public.deleted_items
  FOR EACH ROW EXECUTE FUNCTION public.cm_deleted_items_stamp();

-- Backup triggers ----------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cm_backup_deleted_client()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO public.deleted_items (kind, label, data)
  VALUES ('client', OLD.name, jsonb_build_object(
    'client',   to_jsonb(OLD),
    'tasks',    (SELECT COALESCE(jsonb_agg(to_jsonb(t)), '[]'::jsonb) FROM public.tasks t WHERE t.client_id = OLD.id),
    'projects', (SELECT COALESCE(jsonb_agg(to_jsonb(p)), '[]'::jsonb) FROM public.client_projects p WHERE p.client_id = OLD.id),
    'project_history', (SELECT COALESCE(jsonb_agg(to_jsonb(h)), '[]'::jsonb)
                        FROM public.client_project_history h
                        JOIN public.client_projects p ON p.id = h.project_id
                        WHERE p.client_id = OLD.id)));
  RETURN OLD;
END $$;
DROP TRIGGER IF EXISTS cm_backup_deleted_client ON public.clients;
CREATE TRIGGER cm_backup_deleted_client BEFORE DELETE ON public.clients
  FOR EACH ROW EXECUTE FUNCTION public.cm_backup_deleted_client();

CREATE OR REPLACE FUNCTION public.cm_backup_deleted_implementor()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO public.deleted_items (kind, label, data)
  VALUES ('implementor', OLD.name, to_jsonb(OLD) || jsonb_build_object(
    'client_ids', (SELECT COALESCE(jsonb_agg(c.id), '[]'::jsonb) FROM public.clients c WHERE c.implementor = OLD.name)));
  RETURN OLD;
END $$;
DROP TRIGGER IF EXISTS cm_backup_deleted_implementor ON public.implementors;
CREATE TRIGGER cm_backup_deleted_implementor BEFORE DELETE ON public.implementors
  FOR EACH ROW EXECUTE FUNCTION public.cm_backup_deleted_implementor();

CREATE OR REPLACE FUNCTION public.cm_backup_deleted_module()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO public.deleted_items (kind, label, data)
  VALUES ('module', OLD.name, to_jsonb(OLD) || jsonb_build_object(
    'client_ids', (SELECT COALESCE(jsonb_agg(c.id), '[]'::jsonb) FROM public.clients c WHERE OLD.name = ANY (c.modules))));
  RETURN OLD;
END $$;
DROP TRIGGER IF EXISTS cm_backup_deleted_module ON public.modules;
CREATE TRIGGER cm_backup_deleted_module BEFORE DELETE ON public.modules
  FOR EACH ROW EXECUTE FUNCTION public.cm_backup_deleted_module();

REVOKE ALL ON FUNCTION public.cm_backup_deleted_client(), public.cm_backup_deleted_implementor(),
  public.cm_backup_deleted_module(), public.cm_deleted_items_stamp() FROM PUBLIC, anon, authenticated;

-- Restore ------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.restore_deleted_item(p_id bigint)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  r public.deleted_items;
  v_client_id bigint;
  v_log jsonb;
  v_raw text;
BEGIN
  IF NOT (COALESCE(auth.jwt() -> 'app_metadata' ->> 'role', '') IN ('user','admin')
          AND COALESCE(auth.jwt() ->> 'is_anonymous', 'false') = 'false') THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  SELECT * INTO r FROM public.deleted_items WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Deleted item not found'; END IF;
  IF r.restored_at IS NOT NULL THEN RAISE EXCEPTION 'This item was already restored'; END IF;

  IF r.kind = 'client' THEN
    v_client_id := (r.data -> 'client' ->> 'id')::bigint;
    IF EXISTS (SELECT 1 FROM public.clients WHERE id = v_client_id) THEN
      RAISE EXCEPTION 'A client with this ID already exists';
    END IF;
    INSERT INTO public.clients SELECT * FROM jsonb_populate_record(NULL::public.clients, r.data -> 'client');
    INSERT INTO public.tasks SELECT * FROM jsonb_populate_recordset(NULL::public.tasks, COALESCE(r.data -> 'tasks', '[]'::jsonb))
      ON CONFLICT (id) DO NOTHING;
    INSERT INTO public.client_projects SELECT * FROM jsonb_populate_recordset(NULL::public.client_projects, COALESCE(r.data -> 'projects', '[]'::jsonb))
      ON CONFLICT DO NOTHING;
    INSERT INTO public.client_project_history SELECT * FROM jsonb_populate_recordset(NULL::public.client_project_history, COALESCE(r.data -> 'project_history', '[]'::jsonb))
      ON CONFLICT (id) DO NOTHING;

  ELSIF r.kind = 'implementor' THEN
    INSERT INTO public.implementors (name, email)
      VALUES (r.data ->> 'name', COALESCE(r.data ->> 'email', ''))
      ON CONFLICT (name) DO NOTHING;
    UPDATE public.clients SET implementor = r.data ->> 'name'
      WHERE id IN (SELECT (jsonb_array_elements_text(COALESCE(r.data -> 'client_ids', '[]'::jsonb)))::bigint)
        AND COALESCE(implementor, '') = '';

  ELSIF r.kind = 'module' THEN
    INSERT INTO public.modules (name) VALUES (r.data ->> 'name') ON CONFLICT (name) DO NOTHING;
    UPDATE public.clients SET modules = array_append(COALESCE(modules, '{}'), r.data ->> 'name')
      WHERE id IN (SELECT (jsonb_array_elements_text(COALESCE(r.data -> 'client_ids', '[]'::jsonb)))::bigint)
        AND NOT ((r.data ->> 'name') = ANY (COALESCE(modules, '{}')));

  ELSIF r.kind = 'comment' THEN
    v_client_id := (r.data ->> 'client_id')::bigint;
    IF jsonb_typeof(r.data -> 'entry') IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Invalid comment backup'; END IF;
    SELECT comment INTO v_raw FROM public.clients WHERE id = v_client_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'The client of this comment no longer exists'; END IF;
    BEGIN
      v_log := CASE WHEN COALESCE(btrim(v_raw), '') = '' THEN '[]'::jsonb ELSE v_raw::jsonb END;
      IF jsonb_typeof(v_log) <> 'array' THEN RAISE EXCEPTION 'not an array'; END IF;
    EXCEPTION WHEN others THEN
      v_log := jsonb_build_array(jsonb_build_object('text', v_raw, 'ts', NULL, 'user', ''));
    END;
    SELECT jsonb_agg(e ORDER BY e ->> 'ts' DESC NULLS LAST) INTO v_log
      FROM jsonb_array_elements(v_log || jsonb_build_array(r.data -> 'entry')) e;
    UPDATE public.clients SET comment = v_log::text WHERE id = v_client_id;
  END IF;

  UPDATE public.deleted_items SET restored_at = now(), restored_by = client_monitor_private.actor() WHERE id = p_id;
  RETURN r.label;
END $$;
REVOKE ALL ON FUNCTION public.restore_deleted_item(bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.restore_deleted_item(bigint) TO authenticated;
REVOKE ALL ON FUNCTION client_monitor_private.actor() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION client_monitor_private.actor() TO authenticated;

NOTIFY pgrst, 'reload schema';
