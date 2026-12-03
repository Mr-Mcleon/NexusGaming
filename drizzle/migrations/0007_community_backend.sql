CREATE TABLE public.communities (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 100),
  description text CHECK (description IS NULL OR char_length(description) <= 1000),
  icon text CHECK (icon IS NULL OR char_length(icon) <= 2048),
  owner_id uuid NOT NULL,
  is_public boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX communities_owner_id_idx ON public.communities(owner_id);
CREATE INDEX communities_public_idx ON public.communities(created_at DESC) WHERE is_public;

CREATE TABLE public.community_members (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  community_id uuid NOT NULL REFERENCES public.communities(id) ON DELETE CASCADE,
  user_id uuid NOT NULL,
  role text NOT NULL DEFAULT 'member' CHECK (role IN ('owner','admin','moderator','member')),
  joined_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (community_id, user_id)
);
CREATE UNIQUE INDEX community_members_one_owner ON public.community_members(community_id) WHERE role = 'owner';
CREATE INDEX community_members_user_idx ON public.community_members(user_id, community_id);

CREATE TABLE public.community_channels (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  community_id uuid NOT NULL REFERENCES public.communities(id) ON DELETE CASCADE,
  name text NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 100),
  type text NOT NULL DEFAULT 'text' CHECK (type IN ('text','voice')),
  position integer NOT NULL DEFAULT 0 CHECK (position >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (community_id, type, name)
);

CREATE TABLE public.community_invites (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  community_id uuid NOT NULL REFERENCES public.communities(id) ON DELETE CASCADE,
  created_by uuid NOT NULL,
  invite_code text NOT NULL UNIQUE DEFAULT substr(replace(gen_random_uuid()::text, '-', ''), 1, 16),
  max_uses integer CHECK (max_uses IS NULL OR max_uses BETWEEN 1 AND 10000),
  uses integer NOT NULL DEFAULT 0 CHECK (uses >= 0),
  expires_at timestamptz,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX community_invites_community_idx ON public.community_invites(community_id);

CREATE TABLE public.channel_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  channel_id uuid NOT NULL REFERENCES public.community_channels(id) ON DELETE CASCADE,
  sender_id uuid NOT NULL,
  content text NOT NULL CHECK (char_length(content) BETWEEN 1 AND 4000),
  file_url text,
  file_name text,
  file_type text,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX channel_messages_channel_idx ON public.channel_messages(channel_id, created_at DESC);

-- Helpers
CREATE OR REPLACE FUNCTION public.community_role(_community_id uuid, _user_id uuid)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT role FROM public.community_members WHERE community_id = _community_id AND user_id = _user_id
$$;
CREATE OR REPLACE FUNCTION public.is_community_member(_community_id uuid, _user_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.community_members WHERE community_id = _community_id AND user_id = _user_id)
$$;
CREATE OR REPLACE FUNCTION public.channel_community_id(_channel_id uuid)
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT community_id FROM public.community_channels WHERE id = _channel_id
$$;
REVOKE EXECUTE ON FUNCTION public.community_role(uuid, uuid) FROM public, anon;
REVOKE EXECUTE ON FUNCTION public.is_community_member(uuid, uuid) FROM public, anon;
REVOKE EXECUTE ON FUNCTION public.channel_community_id(uuid) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.community_role(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.is_community_member(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.channel_community_id(uuid) TO authenticated, service_role;

CREATE TRIGGER update_communities_updated_at BEFORE UPDATE ON public.communities
  FOR EACH ROW EXECUTE FUNCTION public.update_updated_at_column();

-- Grants (authenticated only, restricted columns)
GRANT SELECT, DELETE ON public.communities TO authenticated;
GRANT UPDATE (name, description, icon, is_public) ON public.communities TO authenticated;
GRANT SELECT, DELETE ON public.community_members TO authenticated;
GRANT INSERT (community_id, user_id, role) ON public.community_members TO authenticated;
GRANT SELECT, DELETE ON public.community_channels TO authenticated;
GRANT INSERT (community_id, name, type, position) ON public.community_channels TO authenticated;
GRANT UPDATE (name, position) ON public.community_channels TO authenticated;
GRANT SELECT, DELETE ON public.community_invites TO authenticated;
GRANT INSERT (community_id, created_by, max_uses, expires_at) ON public.community_invites TO authenticated;
GRANT UPDATE (is_active) ON public.community_invites TO authenticated;
GRANT SELECT, DELETE ON public.channel_messages TO authenticated;
GRANT INSERT (channel_id, sender_id, content, file_url, file_name, file_type) ON public.channel_messages TO authenticated;
GRANT ALL ON public.communities, public.community_members, public.community_channels, public.community_invites, public.channel_messages TO service_role;

ALTER TABLE public.communities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.community_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.community_channels ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.community_invites ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.channel_messages ENABLE ROW LEVEL SECURITY;

-- communities
CREATE POLICY "Public or member communities are readable" ON public.communities FOR SELECT TO authenticated
  USING (is_public OR id IN (SELECT community_id FROM public.community_members WHERE user_id = (select auth.uid())));
CREATE POLICY "Owner updates community" ON public.communities FOR UPDATE TO authenticated
  USING (public.community_role(id, (select auth.uid())) = 'owner')
  WITH CHECK (public.community_role(id, (select auth.uid())) = 'owner');
CREATE POLICY "Owner deletes community" ON public.communities FOR DELETE TO authenticated
  USING (public.community_role(id, (select auth.uid())) = 'owner');

-- members
CREATE POLICY "Members read membership" ON public.community_members FOR SELECT TO authenticated
  USING (public.is_community_member(community_id, (select auth.uid())));
CREATE POLICY "Join public community as member" ON public.community_members FOR INSERT TO authenticated
  WITH CHECK (user_id = (select auth.uid()) AND role = 'member'
    AND EXISTS (SELECT 1 FROM public.communities c WHERE c.id = community_id AND c.is_public));
CREATE POLICY "Leave or remove non-owner members" ON public.community_members FOR DELETE TO authenticated
  USING (role <> 'owner' AND (
    user_id = (select auth.uid())
    OR public.community_role(community_id, (select auth.uid())) = 'owner'
    OR (public.community_role(community_id, (select auth.uid())) = 'admin' AND role IN ('moderator','member'))
  ));

-- channels
CREATE POLICY "Members read channels" ON public.community_channels FOR SELECT TO authenticated
  USING (public.is_community_member(community_id, (select auth.uid())));
CREATE POLICY "Owner/admin create channels" ON public.community_channels FOR INSERT TO authenticated
  WITH CHECK (public.community_role(community_id, (select auth.uid())) IN ('owner','admin'));
CREATE POLICY "Owner/admin update channels" ON public.community_channels FOR UPDATE TO authenticated
  USING (public.community_role(community_id, (select auth.uid())) IN ('owner','admin'))
  WITH CHECK (public.community_role(community_id, (select auth.uid())) IN ('owner','admin'));
CREATE POLICY "Owner/admin delete channels" ON public.community_channels FOR DELETE TO authenticated
  USING (public.community_role(community_id, (select auth.uid())) IN ('owner','admin'));

-- invites
CREATE POLICY "Owner/admin read invites" ON public.community_invites FOR SELECT TO authenticated
  USING (public.community_role(community_id, (select auth.uid())) IN ('owner','admin'));
CREATE POLICY "Owner/admin create invites" ON public.community_invites FOR INSERT TO authenticated
  WITH CHECK (created_by = (select auth.uid()) AND public.community_role(community_id, (select auth.uid())) IN ('owner','admin'));
CREATE POLICY "Owner/admin revoke invites" ON public.community_invites FOR UPDATE TO authenticated
  USING (public.community_role(community_id, (select auth.uid())) IN ('owner','admin'))
  WITH CHECK (public.community_role(community_id, (select auth.uid())) IN ('owner','admin'));
CREATE POLICY "Owner/admin delete invites" ON public.community_invites FOR DELETE TO authenticated
  USING (public.community_role(community_id, (select auth.uid())) IN ('owner','admin'));

-- channel messages
CREATE POLICY "Members read channel messages" ON public.channel_messages FOR SELECT TO authenticated
  USING (public.is_community_member(public.channel_community_id(channel_id), (select auth.uid())));
CREATE POLICY "Members send own messages" ON public.channel_messages FOR INSERT TO authenticated
  WITH CHECK (sender_id = (select auth.uid())
    AND public.is_community_member(public.channel_community_id(channel_id), (select auth.uid())));
CREATE POLICY "Senders delete own messages" ON public.channel_messages FOR DELETE TO authenticated
  USING (sender_id = (select auth.uid()));

-- RPCs
CREATE OR REPLACE FUNCTION public.create_community(_name text, _description text DEFAULT NULL, _icon text DEFAULT NULL, _is_public boolean DEFAULT true)
RETURNS public.communities LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _me uuid := auth.uid(); _row public.communities;
BEGIN
  IF _me IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501'; END IF;
  INSERT INTO public.communities (name, description, icon, owner_id, is_public)
  VALUES (btrim(_name), NULLIF(btrim(_description), ''), NULLIF(btrim(_icon), ''), _me, COALESCE(_is_public, true))
  RETURNING * INTO _row;
  INSERT INTO public.community_members (community_id, user_id, role) VALUES (_row.id, _me, 'owner');
  INSERT INTO public.community_channels (community_id, name, type, position)
  VALUES (_row.id, 'general', 'text', 0), (_row.id, 'General', 'voice', 1);
  RETURN _row;
END $$;

CREATE OR REPLACE FUNCTION public.accept_community_invite(_invite_code text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _me uuid := auth.uid(); _inv public.community_invites;
BEGIN
  IF _me IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501'; END IF;
  SELECT * INTO _inv FROM public.community_invites WHERE invite_code = btrim(_invite_code) FOR UPDATE;
  IF NOT FOUND OR NOT _inv.is_active THEN RAISE EXCEPTION 'Invalid invite'; END IF;
  IF _inv.expires_at IS NOT NULL AND _inv.expires_at <= now() THEN RAISE EXCEPTION 'Invite expired'; END IF;
  IF public.is_community_member(_inv.community_id, _me) THEN RETURN _inv.community_id; END IF;
  IF _inv.max_uses IS NOT NULL AND _inv.uses >= _inv.max_uses THEN RAISE EXCEPTION 'Invite has reached its limit'; END IF;
  INSERT INTO public.community_members (community_id, user_id, role) VALUES (_inv.community_id, _me, 'member')
  ON CONFLICT (community_id, user_id) DO NOTHING;
  IF FOUND THEN UPDATE public.community_invites SET uses = uses + 1 WHERE id = _inv.id; END IF;
  RETURN _inv.community_id;
END $$;

CREATE OR REPLACE FUNCTION public.set_community_member_role(_community_id uuid, _user_id uuid, _role text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _me uuid := auth.uid(); _caller text; _target text;
BEGIN
  IF _me IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501'; END IF;
  IF _role NOT IN ('admin','moderator','member') THEN RAISE EXCEPTION 'Invalid role'; END IF;
  _caller := public.community_role(_community_id, _me);
  IF _caller IS NULL OR _caller NOT IN ('owner','admin') THEN RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501'; END IF;
  SELECT role INTO _target FROM public.community_members WHERE community_id = _community_id AND user_id = _user_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Member not found'; END IF;
  IF _target = 'owner' THEN RAISE EXCEPTION 'Owner role cannot be changed'; END IF;
  UPDATE public.community_members SET role = _role WHERE community_id = _community_id AND user_id = _user_id;
END $$;

REVOKE EXECUTE ON FUNCTION public.create_community(text, text, text, boolean) FROM public, anon;
REVOKE EXECUTE ON FUNCTION public.accept_community_invite(text) FROM public, anon;
REVOKE EXECUTE ON FUNCTION public.set_community_member_role(uuid, uuid, text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.create_community(text, text, text, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.accept_community_invite(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_community_member_role(uuid, uuid, text) TO authenticated, service_role;

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'channel_messages') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.channel_messages;
  END IF;
END $$;