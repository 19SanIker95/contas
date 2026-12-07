-- ETFs (vendas, dividendos, região/classe), tarefas recorrentes com pessoa,
-- link .ics do calendário. Só acrescenta: não apaga nem altera dados existentes.

------------------------------------------------------------------
-- ETFs
------------------------------------------------------------------
alter table public.etfs add column if not exists regiao text;
alter table public.etfs add column if not exists classe text;

create table if not exists public.etf_vendas (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  etf_id      uuid not null references public.etfs(id) on delete cascade,
  data        date not null,
  quantidade  numeric not null check (quantidade > 0),
  preco       numeric not null check (preco >= 0),
  comissao    numeric not null default 0 check (comissao >= 0),
  criado_em   timestamptz not null default now()
);
create table if not exists public.etf_dividendos (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  etf_id      uuid not null references public.etfs(id) on delete cascade,
  data        date not null,
  bruto       numeric not null check (bruto >= 0),
  retencao    numeric not null default 0 check (retencao >= 0),   -- imposto retido na fonte
  pais        text,                                               -- país da fonte (para o anexo J)
  criado_em   timestamptz not null default now()
);
create index if not exists etf_vendas_user_id_idx on public.etf_vendas (user_id);
create index if not exists etf_vendas_etf_id_idx on public.etf_vendas (etf_id);
create index if not exists etf_dividendos_user_id_idx on public.etf_dividendos (user_id);
create index if not exists etf_dividendos_etf_id_idx on public.etf_dividendos (etf_id);

------------------------------------------------------------------
-- Tarefas: repetição e pessoa responsável
------------------------------------------------------------------
alter table public.tarefas add column if not exists repete text not null default 'nao';
alter table public.tarefas drop constraint if exists tarefas_repete_chk;
alter table public.tarefas add constraint tarefas_repete_chk
  check (repete in ('nao','diaria','semanal','mensal','anual'));
alter table public.tarefas add column if not exists pessoa_id uuid
  references public.familia_pessoas(id) on delete set null;
create index if not exists tarefas_pessoa_id_idx on public.tarefas (pessoa_id);

------------------------------------------------------------------
-- Calendário: link privado .ics (um por utilizador)
------------------------------------------------------------------
create table if not exists public.calendario_ics (
  user_id     uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  token       text not null unique default encode(extensions.gen_random_bytes(24), 'hex'),
  vencimentos boolean not null default true,     -- incluir contas a pagar
  criado_em   timestamptz not null default now()
);

------------------------------------------------------------------
-- RLS
------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['etf_vendas','etf_dividendos','calendario_ics'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "só os meus" on public.%I', t);
    execute format('create policy "só os meus" on public.%I for all to authenticated
                    using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id)', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

------------------------------------------------------------------
-- Cópia de segurança semanal: inclui as tabelas novas
------------------------------------------------------------------
create or replace function public.enviar_copias_seguranca()
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
  u record; t text; j jsonb; tabelas jsonb; chave text; ficheiro text; n int;
  tabs text[] := array['contas','categorias','recorrentes','transacoes','transferencias_recorrentes',
    'transferencias','etfs','etf_compras','etf_vendas','etf_dividendos','faturas','familia_pessoas','tarefas',
    'vencimentos','patrimonio_historico','metas','meta_movimentos','ferias_direito','eventos',
    'contadores','tarifarios','precos_tarifario','leituras','faturas_consumo','metas_consumo','eventos_casa'];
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
