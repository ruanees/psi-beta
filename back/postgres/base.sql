-- O que o Supabase entrega pronto e as migrations do Senda usam, para rodar
-- num Postgres comum (Neon, pelo Hyperdrive do Cloudflare). Vem antes da
-- primeira migration, só uma vez, num banco vazio.
--
-- As migrations continuam escritas para o Supabase: este arquivo é o que
-- falta para elas não perceberem a diferença. Fica igual ao Supabase em
-- papéis, privilégios padrão, schema `extensions` e no pedaço do `auth` que o
-- banco lê (auth.uid, auth.jwt, auth.users, auth.mfa_factors).
--
-- Quem chama se identifica do mesmo jeito que no PostgREST: dentro da
-- transação, `set local role authenticated` e o JWT já validado em
-- `request.jwt.claims` (set_config local). É o que as provas pgTAP já fazem.

-- ------------------------------------------------------------ papéis
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then
    create role anon nologin noinherit;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    create role authenticated nologin noinherit;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then
    create role service_role nologin noinherit bypassrls;
  end if;
end
$$;

-- Quem conecta (o usuário do Neon, pelo Hyperdrive) precisa poder assumir os papéis.
grant anon, authenticated, service_role to current_user;

-- ------------------------------------------------------------ schemas
create schema if not exists extensions;
grant usage on schema extensions to anon, authenticated, service_role;

-- Como no Supabase: extensões em `extensions`, que fica no caminho de busca
-- (as provas chamam as funções do pgTAP sem schema).
do $$
begin
  execute format('alter database %I set search_path = "$user", public, extensions', current_database());
end
$$;

-- Privilégios padrão do schema public iguais aos do Supabase: as migrations
-- partem deles e fecham o que precisa com revoke.
grant usage on schema public to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;

-- ------------------------------------------------------------ auth
create schema if not exists auth;
grant usage on schema auth to anon, authenticated, service_role;

-- As colunas que o banco do Senda lê, mais as que o login novo precisa para
-- receber as contas do Supabase sem pedir senha nova (o hash bcrypt do
-- GoTrue confere com crypt() do pgcrypto).
create table if not exists auth.users (
  id uuid primary key,
  email text unique,
  encrypted_password text,
  email_confirmed_at timestamptz,
  last_sign_in_at timestamptz,
  banned_until timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists auth.mfa_factors (
  id uuid primary key,
  user_id uuid not null references auth.users (id) on delete cascade,
  friendly_name text,
  factor_type text not null default 'totp',
  status text not null check (status in ('verified', 'unverified')),
  secret text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- O mesmo corpo das funções do Supabase.
create or replace function auth.jwt() returns jsonb
language sql stable as $$
  select coalesce(
    nullif(current_setting('request.jwt.claim', true), ''),
    nullif(current_setting('request.jwt.claims', true), '')
  )::jsonb;
$$;

create or replace function auth.uid() returns uuid
language sql stable as $$
  select coalesce(
    nullif(current_setting('request.jwt.claim.sub', true), ''),
    (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')
  )::uuid;
$$;

create or replace function auth.role() returns text
language sql stable as $$
  select coalesce(
    nullif(current_setting('request.jwt.claim.role', true), ''),
    (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role')
  )::text;
$$;

grant execute on function auth.jwt(), auth.uid(), auth.role() to anon, authenticated, service_role;
