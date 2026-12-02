create type workspace_role     as enum ('owner', 'admin', 'member');
create type invitation_status  as enum ('pending', 'accepted', 'revoked');
create type conversation_kind  as enum ('channel', 'ai', 'dm');
create type permission_level   as enum ('off', 'ask_first', 'allowed');
create type ai_permission_key  as enum ('proactive_suggestions', 'create_tasks', 'write_documents', 'write_memory', 'integrations');
create type memory_type        as enum ('decision', 'goal', 'project', 'note');
create type memory_status      as enum ('open', 'closed');
create type memory_visibility  as enum ('team', 'private');
create type memory_mode        as enum ('off', 'ask_first', 'always');
create type notify_level       as enum ('off', 'mentions', 'all');

alter table public.profiles
  add column role_title text,
  add column bio text check (char_length(bio) <= 160),
  add column avatar_url text;

revoke update on public.profiles from anon, authenticated;
grant update (full_name, role_title, bio, avatar_url) on public.profiles to authenticated;

drop policy "Users manage own workspaces" on public.workspaces;
alter table public.workspaces rename column user_id to owner_id;
alter index idx_workspaces_user rename to idx_workspaces_owner;
alter table public.workspaces
  add column industry text,
  add column team_size text check (team_size in ('2-3', '4-6', '7-10')),
  add column onboarded_at timestamptz;

revoke update on public.workspaces from anon, authenticated;
grant update (name, industry, team_size, onboarded_at, system_instructions, local_folder_path)
  on public.workspaces to authenticated;

-- ---------- 4. Mitglieder ---------
create table public.workspace_members (
  workspace_id uuid references public.workspaces(id) on delete cascade,
  user_id      uuid references public.profiles(id) on delete cascade,
  role         workspace_role not null,
  created_at   timestamptz not null default now(),
  primary key (workspace_id, user_id)
);
create unique index uq_one_owner_per_workspace on public.workspace_members(workspace_id) where role = 'owner';
create index idx_members_user on public.workspace_members(user_id);

create or replace function public.is_workspace_member(ws uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.workspace_members
    where workspace_id = ws and user_id = auth.uid()
  );
$$;

create or replace function public.workspace_role_of(ws uuid)
returns public.workspace_role language sql stable security definer set search_path = '' as $$
  select role from public.workspace_members
  where workspace_id = ws and user_id = auth.uid();
$$;

create or replace function public.is_workspace_admin(ws uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(public.workspace_role_of(ws) in ('owner', 'admin'), false);
$$;

create or replace function public.guard_member_change()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;

  if tg_op = 'UPDATE' then
    if old.role = 'owner' or new.role = 'owner' then
      raise exception 'Die Owner-Rolle kann nicht geändert werden';
    end if;
    if old.role = 'admin' and new.role <> 'admin'
       and public.workspace_role_of(old.workspace_id) <> 'owner' then
      raise exception 'Nur der Owner darf Admins herabstufen';
    end if;
    return new;
  end if;

  if old.role = 'owner' and exists (select 1 from public.workspaces where id = old.workspace_id) then
    raise exception 'Der Owner kann nicht entfernt werden';
  end if;
  if old.role = 'admin' and old.user_id <> auth.uid()
     and public.workspace_role_of(old.workspace_id) <> 'owner' then
    raise exception 'Nur der Owner darf Admins entfernen';
  end if;
  return old;
end;
$$;

create trigger guard_member_change
  before update or delete on public.workspace_members
  for each row execute function public.guard_member_change();

alter table public.workspace_members enable row level security;

create policy "Members see members" on public.workspace_members
  for select using (public.is_workspace_member(workspace_id));
create policy "Admins change roles" on public.workspace_members
  for update using (public.is_workspace_admin(workspace_id))
  with check (public.is_workspace_admin(workspace_id));
create policy "Admins remove members, members can leave" on public.workspace_members
  for delete using (public.is_workspace_admin(workspace_id) or user_id = auth.uid());

create policy "Members view workspace" on public.workspaces
  for select using (owner_id = auth.uid() or public.is_workspace_member(id));
create policy "Users create own workspace" on public.workspaces
  for insert with check (owner_id = auth.uid());
create policy "Admins update workspace" on public.workspaces
  for update using (public.is_workspace_admin(id))
  with check (public.is_workspace_admin(id));
create policy "Owner deletes workspace" on public.workspaces
  for delete using (owner_id = auth.uid());

create table public.invitations (
  id           uuid default gen_random_uuid() primary key,
  workspace_id uuid references public.workspaces(id) on delete cascade not null,
  email        text not null check (email = lower(email)),
  role         workspace_role not null default 'member' check (role in ('admin', 'member')),
  token        uuid not null default gen_random_uuid() unique,
  status       invitation_status not null default 'pending',
  invited_by   uuid references public.profiles(id) on delete set null,
  accepted_by  uuid references public.profiles(id) on delete set null,
  expires_at   timestamptz not null default now() + interval '7 days',
  created_at   timestamptz not null default now(),
  accepted_at  timestamptz
);
create unique index uq_pending_invite on public.invitations(workspace_id, email) where status = 'pending';

alter table public.invitations enable row level security;
create policy "Admins view invitations" on public.invitations
  for select using (public.is_workspace_admin(workspace_id));
create policy "Admins invite (members and admins)" on public.invitations
  for insert with check (public.is_workspace_admin(workspace_id) and invited_by = auth.uid());
create policy "Admins revoke invitations" on public.invitations
  for update using (public.is_workspace_admin(workspace_id))
  with check (public.is_workspace_admin(workspace_id));

revoke update on public.invitations from anon, authenticated;
grant update (status) on public.invitations to authenticated;

create or replace function public.get_invitation(p_token uuid)
returns table (workspace_name text, role public.workspace_role, email text,
               status public.invitation_status, expires_at timestamptz, invited_by_name text)
language sql stable security definer set search_path = '' as $$
  select w.name, i.role, i.email, i.status, i.expires_at, p.full_name
  from public.invitations i
  join public.workspaces w on w.id = i.workspace_id
  left join public.profiles p on p.id = i.invited_by
  where i.token = p_token;
$$;

create or replace function public.accept_invitation(p_token uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  inv public.invitations;
  user_email text;
  confirmed timestamptz;
begin
  if auth.uid() is null then raise exception 'Nicht angemeldet'; end if;

  select lower(email), email_confirmed_at into user_email, confirmed
  from auth.users where id = auth.uid();
  if confirmed is null then raise exception 'E-Mail-Adresse noch nicht bestätigt'; end if;

  select * into inv from public.invitations where token = p_token for update;
  if not found or inv.status <> 'pending' or inv.expires_at < now() then
    raise exception 'Einladung ungültig oder abgelaufen';
  end if;
  if inv.email <> user_email then
    raise exception 'Diese Einladung gilt für eine andere E-Mail-Adresse';
  end if;

  insert into public.workspace_members (workspace_id, user_id, role)
  values (inv.workspace_id, auth.uid(), inv.role)
  on conflict do nothing;

  update public.invitations
  set status = 'accepted', accepted_by = auth.uid(), accepted_at = now()
  where id = inv.id;

  return inv.workspace_id;
end;
$$;

revoke execute on function public.accept_invitation(uuid) from public, anon;
grant  execute on function public.accept_invitation(uuid) to authenticated;
grant  execute on function public.get_invitation(uuid) to anon, authenticated;

create table public.conversations (
  id           uuid default gen_random_uuid() primary key,
  workspace_id uuid references public.workspaces(id) on delete cascade not null,
  kind         conversation_kind not null,
  name         text,                                       
  memory_mode  memory_mode not null default 'ask_first',   
  created_by   uuid references public.profiles(id) on delete set null,
  created_at   timestamptz not null default now(),
  check ((kind = 'channel') = (name is not null))
);
create unique index uq_channel_name on public.conversations(workspace_id, name) where kind = 'channel';

create table public.conversation_participants (
  conversation_id uuid references public.conversations(id) on delete cascade,
  user_id         uuid references public.profiles(id) on delete cascade,
  primary key (conversation_id, user_id)
);
create index idx_participants_user on public.conversation_participants(user_id);

create table public.messages (
  id              uuid default gen_random_uuid() primary key,
  conversation_id uuid references public.conversations(id) on delete cascade not null,
  sender_id       uuid references public.profiles(id) on delete set null,
  is_ai           boolean not null default false,
  content         text not null,
  metadata        jsonb not null default '{}'::jsonb, 
  created_at      timestamptz not null default now()
);
create index idx_messages_conversation on public.messages(conversation_id, created_at);

create or replace function public.can_access_conversation(conv uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.conversations c
    where c.id = conv and (
      (c.kind = 'channel' and public.is_workspace_member(c.workspace_id))
      or exists (
        select 1 from public.conversation_participants p
        where p.conversation_id = c.id and p.user_id = auth.uid()
      )
    )
  );
$$;

create or replace function public.start_ai_chat(p_workspace uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare conv uuid;
begin
  if not public.is_workspace_member(p_workspace) then
    raise exception 'Kein Mitglied dieses Workspaces';
  end if;

  select c.id into conv
  from public.conversations c
  join public.conversation_participants p on p.conversation_id = c.id
  where c.workspace_id = p_workspace and c.kind = 'ai' and p.user_id = auth.uid()
  limit 1;
  if found then return conv; end if;

  insert into public.conversations (workspace_id, kind, created_by)
  values (p_workspace, 'ai', auth.uid()) returning id into conv;
  insert into public.conversation_participants values (conv, auth.uid());
  return conv;
end;
$$;

create or replace function public.start_dm(p_workspace uuid, p_other uuid)
returns uuid language plpgsql security definer set search_path = '' as $$
declare conv uuid;
begin
  if p_other = auth.uid() then raise exception 'Keine DM an sich selbst'; end if;
  if not public.is_workspace_member(p_workspace) then
    raise exception 'Kein Mitglied dieses Workspaces';
  end if;
  if not exists (select 1 from public.workspace_members
                 where workspace_id = p_workspace and user_id = p_other) then
    raise exception 'Empfänger ist kein Mitglied dieses Workspaces';
  end if;

  select c.id into conv
  from public.conversations c
  where c.workspace_id = p_workspace and c.kind = 'dm'
    and exists (select 1 from public.conversation_participants where conversation_id = c.id and user_id = auth.uid())
    and exists (select 1 from public.conversation_participants where conversation_id = c.id and user_id = p_other)
  limit 1;
  if found then return conv; end if;

  insert into public.conversations (workspace_id, kind, created_by)
  values (p_workspace, 'dm', auth.uid()) returning id into conv;
  insert into public.conversation_participants values (conv, auth.uid()), (conv, p_other);
  return conv;
end;
$$;

revoke execute on function public.start_ai_chat(uuid)       from public, anon;
revoke execute on function public.start_dm(uuid, uuid)      from public, anon;
grant  execute on function public.start_ai_chat(uuid)       to authenticated;
grant  execute on function public.start_dm(uuid, uuid)      to authenticated;

alter table public.conversations             enable row level security;
alter table public.conversation_participants enable row level security;
alter table public.messages                  enable row level security;

create policy "Access own conversations" on public.conversations
  for select using (public.can_access_conversation(id));
create policy "Participants set memory mode" on public.conversations
  for update using (kind = 'ai' and public.can_access_conversation(id))
  with check (kind = 'ai' and public.can_access_conversation(id));
revoke update on public.conversations from anon, authenticated;
grant update (memory_mode) on public.conversations to authenticated;

create policy "See participants of own conversations" on public.conversation_participants
  for select using (user_id = auth.uid() or public.can_access_conversation(conversation_id));

create policy "Read messages of accessible conversations" on public.messages
  for select using (public.can_access_conversation(conversation_id));
create policy "Send own messages" on public.messages
  for insert with check (
    sender_id = auth.uid() and is_ai = false and public.can_access_conversation(conversation_id)
  );

alter publication supabase_realtime add table public.messages;

create table public.ai_permissions (
  workspace_id uuid references public.workspaces(id) on delete cascade,
  key          ai_permission_key,
  level        permission_level not null default 'ask_first',
  updated_by   uuid references public.profiles(id) on delete set null,
  updated_at   timestamptz not null default now(),
  primary key (workspace_id, key)
);

create or replace function public.touch_ai_permission()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end;
$$;
create trigger touch_ai_permission
  before update on public.ai_permissions
  for each row execute function public.touch_ai_permission();

alter table public.ai_permissions enable row level security;
create policy "Members read AI permissions" on public.ai_permissions
  for select using (public.is_workspace_member(workspace_id));
create policy "Admins change AI permissions" on public.ai_permissions
  for update using (public.is_workspace_admin(workspace_id))
  with check (public.is_workspace_admin(workspace_id));
revoke update on public.ai_permissions from anon, authenticated;
grant update (level) on public.ai_permissions to authenticated;

create table public.user_settings (
  user_id     uuid references public.profiles(id) on delete cascade primary key,
  notify_chat notify_level not null default 'mentions',
  notify_ai   notify_level not null default 'all',
  updated_at  timestamptz not null default now()
);
alter table public.user_settings enable row level security;
create policy "Users manage own settings" on public.user_settings
  for all using (auth.uid() = user_id) with check (auth.uid() = user_id);

create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (id, email, full_name)
  values (new.id, new.email, new.raw_user_meta_data ->> 'full_name');
  insert into public.user_settings (user_id) values (new.id);
  return new;
end;
$$;

alter table public.memories
  add column title text,
  add column type memory_type not null default 'note',
  add column status memory_status,       
  add column visibility memory_visibility not null default 'team',
  add constraint memories_status_only_for_decisions check (status is null or type = 'decision');

drop policy "Users manage own memories" on public.memories;

create policy "Read team memory and own private memory" on public.memories
  for select using (
    user_id = auth.uid()
    or (workspace_id is not null and visibility = 'team' and public.is_workspace_member(workspace_id))
  );
create policy "Members write own memory" on public.memories
  for insert with check (
    user_id = auth.uid() and (workspace_id is null or public.is_workspace_member(workspace_id))
  );
create policy "Authors and admins edit memory" on public.memories
  for update using (
    user_id = auth.uid()
    or (workspace_id is not null and visibility = 'team' and public.is_workspace_admin(workspace_id))
  ) with check (
    user_id = auth.uid()
    or (workspace_id is not null and visibility = 'team' and public.is_workspace_admin(workspace_id))
  );
create policy "Authors and admins delete memory" on public.memories
  for delete using (
    user_id = auth.uid()
    or (workspace_id is not null and visibility = 'team' and public.is_workspace_admin(workspace_id))
  );

create index idx_memories_workspace_visibility on public.memories(workspace_id, visibility, created_at desc);

create or replace function public.bootstrap_workspace(ws uuid, owner_uid uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into public.workspace_members (workspace_id, user_id, role)
  values (ws, owner_uid, 'owner') on conflict do nothing;

  insert into public.conversations (workspace_id, kind, name, created_by)
  select ws, 'channel', 'general', owner_uid
  where not exists (
    select 1 from public.conversations
    where workspace_id = ws and kind = 'channel' and name = 'general'
  );

  insert into public.ai_permissions (workspace_id, key, level) values
    (ws, 'proactive_suggestions', 'allowed'),
    (ws, 'create_tasks',          'ask_first'),
    (ws, 'write_documents',       'ask_first'),
    (ws, 'write_memory',          'ask_first'),
    (ws, 'integrations',          'off')
  on conflict do nothing;
end;
$$;
revoke execute on function public.bootstrap_workspace(uuid, uuid) from public, anon, authenticated;

create or replace function public.on_workspace_created()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform public.bootstrap_workspace(new.id, new.owner_id);
  return new;
end;
$$;
create trigger on_workspace_created
  after insert on public.workspaces
  for each row execute function public.on_workspace_created();

create view public.workspace_member_profiles as
select wm.workspace_id, wm.user_id, wm.role, wm.created_at as joined_at,
       p.full_name, p.email, p.role_title, p.bio, p.avatar_url
from public.workspace_members wm
join public.profiles p on p.id = wm.user_id
where public.is_workspace_member(wm.workspace_id);

revoke all on public.workspace_member_profiles from anon;
grant select on public.workspace_member_profiles to authenticated;

select public.bootstrap_workspace(id, owner_id) from public.workspaces;
insert into public.user_settings (user_id) select id from public.profiles on conflict do nothing;