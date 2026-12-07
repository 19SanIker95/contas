-- Partilha familiar: um membro (por email) tem acesso a áreas escolhidas dos dados do dono.
-- Áreas: 'calendario' (eventos, pessoas, férias) e 'compras' (lista de compras).
-- Os dados continuam a pertencer ao dono (user_id = dono).

------------------------------------------------------------------
-- Partilhas
------------------------------------------------------------------
create table if not exists public.partilhas (
  id            uuid primary key default gen_random_uuid(),
  dono_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  membro_email  text not null check (membro_email = lower(trim(membro_email)) and membro_email like '%@%'),
  areas         text[] not null default array['calendario','compras']
                check (areas <@ array['calendario','compras']::text[] and cardinality(areas) > 0),
  criado_em     timestamptz not null default now(),
  unique (dono_id, membro_email)
);
create index if not exists partilhas_membro_email_idx on public.partilhas (membro_email);

-- Email de quem está com sessão iniciada (auth.users não é legível pelos utilizadores).
create or replace function public.meu_email()
returns text language sql stable security definer set search_path = ''
as $$ select lower(email) from auth.users where id = auth.uid() $$;
revoke execute on function public.meu_email() from public, anon;
grant execute on function public.meu_email() to authenticated;

-- Donos que partilham a área indicada com quem está com sessão iniciada.
create or replace function public.donos_partilha(area text)
returns setof uuid language sql stable security invoker set search_path = ''
as $$ select p.dono_id from public.partilhas p
      where p.membro_email = (select public.meu_email()) and area = any(p.areas) $$;
revoke execute on function public.donos_partilha(text) from public, anon;
grant execute on function public.donos_partilha(text) to authenticated;

alter table public.partilhas enable row level security;
drop policy if exists "dono gere" on public.partilhas;
create policy "dono gere" on public.partilhas for all to authenticated
  using ((select auth.uid()) = dono_id)
  with check ((select auth.uid()) = dono_id
              and membro_email <> (select public.meu_email())
              and not (select public.e_convidado()));
drop policy if exists "membro vê" on public.partilhas;
create policy "membro vê" on public.partilhas for select to authenticated
  using (membro_email = (select public.meu_email()));
grant select, insert, update, delete on public.partilhas to authenticated;

------------------------------------------------------------------
-- Calendário: eventos, pessoas e férias passam a aceitar membros
------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['eventos','familia_pessoas','ferias_direito'] loop
    execute format('drop policy if exists "só as minhas" on public.%I', t);
    execute format('drop policy if exists "dono ou membro" on public.%I', t);
    execute format($p$create policy "dono ou membro" on public.%I for all to authenticated
      using ((select auth.uid()) = user_id or user_id in (select public.donos_partilha('calendario')))
      with check ((select auth.uid()) = user_id or user_id in (select public.donos_partilha('calendario')))$p$, t);
  end loop;
end $$;

------------------------------------------------------------------
-- Lista de compras
------------------------------------------------------------------
create table if not exists public.compras (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null default auth.uid() references auth.users(id) on delete cascade,  -- dono da lista
  item         text not null check (length(item) between 1 and 120),
  quantidade   text check (quantidade is null or length(quantidade) <= 30),
  seccao       text not null default 'outros',
  comprado     boolean not null default false,
  comprado_em  timestamptz,
  criado_por   uuid default auth.uid() references auth.users(id) on delete set null,
  criado_em    timestamptz not null default now()
);
create index if not exists compras_user_id_idx on public.compras (user_id);
create index if not exists compras_criado_por_idx on public.compras (criado_por);
alter table public.compras enable row level security;
drop policy if exists "dono ou membro" on public.compras;
create policy "dono ou membro" on public.compras for all to authenticated
  using ((select auth.uid()) = user_id or user_id in (select public.donos_partilha('compras')))
  with check ((select auth.uid()) = user_id or user_id in (select public.donos_partilha('compras')));
grant select, insert, update, delete on public.compras to authenticated;
-- Tempo real (as alterações aparecem logo no outro telemóvel; respeita as políticas acima)
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'compras') then
    alter publication supabase_realtime add table public.compras;
  end if;
end $$;

------------------------------------------------------------------
-- Link .ics: um membro pode criar o seu link para o calendário do dono
------------------------------------------------------------------
alter table public.calendario_ics add column if not exists dono_id uuid references auth.users(id) on delete cascade;
drop policy if exists "só os meus" on public.calendario_ics;
create policy "só os meus" on public.calendario_ics for all to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id
              and (dono_id is null or dono_id = (select auth.uid()) or dono_id in (select public.donos_partilha('calendario'))));

------------------------------------------------------------------
-- Partilha com a Diana (calendário e lista de compras)
------------------------------------------------------------------
insert into public.partilhas (dono_id, membro_email, areas)
select id, 'dianac_soares@hotmail.com', array['calendario','compras'] from auth.users where email = 'tiagocanedo33@gmail.com'
on conflict (dono_id, membro_email) do update set areas = excluded.areas;

------------------------------------------------------------------
-- Cópia de segurança semanal: inclui a lista de compras
------------------------------------------------------------------
create or replace function public.enviar_copias_seguranca()
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
  u record; t text; j jsonb; tabelas jsonb; chave text; ficheiro text; n int;
  tabs text[] := array['contas','categorias','recorrentes','transacoes','transferencias_recorrentes',
    'transferencias','etfs','etf_compras','etf_vendas','etf_dividendos','faturas','familia_pessoas','tarefas',
    'vencimentos','patrimonio_historico','metas','meta_movimentos','ferias_direito','eventos',
    'contadores','tarifarios','precos_tarifario','leituras','faturas_consumo','metas_consumo','eventos_casa',
    'compras'];
begin
  select decrypted_secret into chave from vault.decrypted_secrets where name = 'resend_api_key';
  if chave is null then return; end if;
  for u in
    select a.user_id, a.email as destino, au.email as conta
    from public.alertas_config a join auth.users au on au.id = a.user_id
    where a.email is not null and au.email <> 'usertest@test.com'
  loop
    tabelas := '{}'::jsonb; n := 0;
    foreach t in array tabs loop
      execute format('select coalesce(jsonb_agg(to_jsonb(x) order by x.id), ''[]''::jsonb) from public.%I x where x.user_id = $1', t)
        into j using u.user_id;
      tabelas := tabelas || jsonb_build_object(t, j);
      n := n + jsonb_array_length(j);
    end loop;
    ficheiro := replace(encode(convert_to(jsonb_build_object(
      'versao', 1, 'criado_em', to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
      'email', u.conta, 'tabelas', tabelas)::text, 'UTF8'), 'base64'), E'\n', '');
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      headers := jsonb_build_object('Authorization', 'Bearer ' || chave, 'Content-Type', 'application/json'),
      body := jsonb_build_object(
        'from', 'Contas <onboarding@resend.dev>', 'to', jsonb_build_array(u.destino),
        'subject', 'Cópia de segurança semanal (' || to_char(now() at time zone 'Europe/Lisbon', 'DD/MM/YYYY') || ')',
        'text', 'Em anexo segue a cópia de segurança semanal da app (' || n || ' registos).' || E'\n\n'
          || 'Para restaurar: menu → Cópia de segurança → «Restaurar de um ficheiro…».',
        'attachments', jsonb_build_array(jsonb_build_object(
          'filename', 'copia-seguranca-' || to_char(now() at time zone 'Europe/Lisbon', 'YYYY-MM-DD') || '.json',
          'content', ficheiro))),
      timeout_milliseconds := 20000);
  end loop;
end $function$;
revoke execute on function public.enviar_copias_seguranca() from public, anon, authenticated;
