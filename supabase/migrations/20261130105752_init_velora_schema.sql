create extension if not exists vector;

create type subscription_tier as enum ('free', 'pro', 'max');

create table public.profiles (
  id uuid references auth.users on delete cascade primary key,
  email text not null,
  full_name text,
  tier subscription_tier not null default 'free',
  stripe_customer_id text unique,
  stripe_subscription_id text unique,
  subscription_status text default 'inactive',
  current_period_end timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = ''
as $$
begin
  insert into public.profiles (id, email, full_name)
  values (
    new.id,
    new.email,
    new.raw_user_meta_data ->> 'full_name'
  );
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

create table public.workspaces (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  name text not null,
  local_folder_path text, 
  system_instructions text, 
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create type task_status as enum ('pending', 'running', 'awaiting_approval', 'completed', 'failed');

create table public.tasks (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  workspace_id uuid references public.workspaces(id) on delete set null,
  title text not null,
  prompt text not null,
  status task_status not null default 'pending',
  is_recurring boolean not null default false,
  cron_schedule text, 
  steps_log jsonb not null default '[]'::jsonb, 
  result_summary text,
  tokens_used integer not null default 0,
  created_at timestamptz not null default now(),
  completed_at timestamptz
);

create table public.memories (
  id uuid default gen_random_uuid() primary key,
  user_id uuid references public.profiles(id) on delete cascade not null,
  workspace_id uuid references public.workspaces(id) on delete cascade, 
  content text not null,
  embedding vector(1536), 
  metadata jsonb default '{}'::jsonb,
  created_at timestamptz not null default now()
);

alter table public.profiles enable row level security;
alter table public.workspaces enable row level security;
alter table public.tasks enable row level security;
alter table public.memories enable row level security;

create policy "Users can view own profile" on public.profiles
  for select using (auth.uid() = id);
create policy "Users can update own profile details" on public.profiles
  for update using (auth.uid() = id);

create policy "Users manage own workspaces" on public.workspaces
  for all using (auth.uid() = user_id);

create policy "Users manage own tasks" on public.tasks
  for all using (auth.uid() = user_id);

create policy "Users manage own memories" on public.memories
  for all using (auth.uid() = user_id);

create index idx_workspaces_user on public.workspaces(user_id);
create index idx_tasks_user_status on public.tasks(user_id, status);
create index idx_memories_user_workspace on public.memories(user_id, workspace_id)