-- Carro: prazos (inspeção, seguro, IUC, revisões) com avisos, e registo de reparações e despesas.

create table if not exists public.carros (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null default auth.uid() references auth.users(id) on delete cascade,
  nome            text not null check (length(nome) between 1 and 60),
  matricula       text,
  marca_modelo    text,
  data_matricula  date,                 -- data da 1.ª matrícula (calcula a inspeção)
  km_atual        numeric check (km_atual is null or km_atual >= 0),
  km_em           date,
  criado_em       timestamptz not null default now()
);

create table if not exists public.carro_prazos (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  carro_id      uuid not null references public.carros(id) on delete cascade,
  tipo          text not null check (tipo in ('inspecao','seguro','iuc','revisao','outro')),
  descricao     text,
  data          date not null,
  valor         numeric check (valor is null or valor >= 0),
  repete        text not null default 'nao' check (repete in ('nao','ipo','meses')),
  repete_meses  int check (repete_meses is null or repete_meses between 1 and 120),
  aviso_dias    int check (aviso_dias is null or aviso_dias between 0 and 90),
  avisado_em    timestamptz,
  feito         boolean not null default false,
  feito_em      date,
  criado_em     timestamptz not null default now()
);

create table if not exists public.carro_registos (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  carro_id      uuid not null references public.carros(id) on delete cascade,
  data          date not null,
  tipo          text not null check (tipo in ('reparacao','revisao','pneus','inspecao','seguro','iuc','combustivel','outro')),
  descricao     text,
  km            numeric check (km is null or km >= 0),
  valor         numeric not null default 0 check (valor >= 0),
  oficina       text,
  prazo_id      uuid references public.carro_prazos(id) on delete set null,
  transacao_id  uuid references public.transacoes(id) on delete set null,
  criado_em     timestamptz not null default now()
);

create index if not exists carros_user_id_idx on public.carros (user_id);
create index if not exists carro_prazos_user_id_idx on public.carro_prazos (user_id);
create index if not exists carro_prazos_carro_id_idx on public.carro_prazos (carro_id);
create index if not exists carro_registos_user_id_idx on public.carro_registos (user_id);
create index if not exists carro_registos_carro_id_idx on public.carro_registos (carro_id);
create index if not exists carro_registos_prazo_id_idx on public.carro_registos (prazo_id);
create index if not exists carro_registos_transacao_id_idx on public.carro_registos (transacao_id);

do $$
declare t text;
begin
  foreach t in array array['carros','carro_prazos','carro_registos'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "só os meus" on public.%I', t);
    execute format('create policy "só os meus" on public.%I for all to authenticated
                    using ((select auth.uid()) = user_id) with check ((select auth.uid()) = user_id)', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

-- Avisos dos prazos do carro (às 09:00 do dia escolhido), pelos canais das definições de alertas.
create or replace function public.enviar_alertas_carro()
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
  p record; c record; chave text; hoje date; quando text; val text; html text; txt text; tit text;
  TIPO jsonb := '{"inspecao":"Inspeção","seguro":"Seguro","iuc":"IUC","revisao":"Revisão","outro":"Carro"}';
begin
  select decrypted_secret into chave from vault.decrypted_secrets where name = 'resend_api_key';
  hoje := (now() at time zone 'Europe/Lisbon')::date;
  for p in
    select x.*, k.nome as carro, k.matricula from carro_prazos x join carros k on k.id = x.carro_id
    where not x.feito and x.aviso_dias is not null and x.avisado_em is null
      and ((x.data - x.aviso_dias)::timestamp + interval '9 hours') <= (now() at time zone 'Europe/Lisbon')
      and x.data >= hoje - 1
    order by x.data limit 50
  loop
    select * into c from alertas_config where user_id = p.user_id;
    if not found or not (c.canal_email or c.canal_push) then continue; end if;
    tit := (TIPO ->> p.tipo) || coalesce(' — ' || nullif(p.descricao, ''), '');
    quando := to_char(p.data, 'DD/MM/YYYY');
    val := case when p.valor is null then '' else replace(to_char(p.valor, 'FM999999990.00'), '.', ',') || ' €' end;
    html := '<div style="font-family:Arial,sans-serif;max-width:520px;margin:auto;padding:24px;border:1px solid #cdd8d2;border-radius:12px;color:#17262f">'
      || '<p style="margin:0 0 4px;color:#5d6e75;font-size:13px">Carro · ' || esc_html(p.carro) || coalesce(' (' || esc_html(p.matricula) || ')', '') || '</p>'
      || '<h2 style="margin:0 0 12px">' || esc_html(tit) || '</h2>'
      || '<p style="margin:0 0 4px;font-size:16px">Data limite: <b>' || quando || '</b></p>'
      || case when val <> '' then '<p style="margin:0;font-size:16px">Valor previsto: <b>' || val || '</b></p>' else '' end
      || '</div>';
    txt := tit || ' (' || p.carro || ')' || E'\nData limite: ' || quando || case when val <> '' then E'\nValor previsto: ' || val else '' end;
    if c.canal_email and c.email is not null and chave is not null then
      perform net.http_post(
        url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || chave, 'Content-Type', 'application/json'),
        body := jsonb_build_object('from', 'Carro <onboarding@resend.dev>', 'to', jsonb_build_array(c.email),
                 'subject', tit || ' — ' || p.carro || ' (' || quando || ')', 'text', txt, 'html', html));
    end if;
    if c.canal_push and c.ntfy_topic is not null then
      perform net.http_post(
        url := 'https://ntfy.sh',
        body := jsonb_build_object('topic', c.ntfy_topic, 'title', tit, 'message', p.carro || ' · ' || quando || case when val <> '' then ' · ' || val else '' end,
                 'priority', 4, 'tags', jsonb_build_array('red_car')));
    end if;
    update carro_prazos set avisado_em = now() where id = p.id;
  end loop;
end $function$;
revoke execute on function public.enviar_alertas_carro() from public, anon, authenticated;

select cron.unschedule('alertas-carro') where exists (select 1 from cron.job where jobname = 'alertas-carro');
select cron.schedule('alertas-carro', '*/5 * * * *', $$select public.enviar_alertas_carro()$$);

-- Cópia de segurança semanal: inclui o carro
create or replace function public.enviar_copias_seguranca()
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
  u record; t text; j jsonb; tabelas jsonb; chave text; ficheiro text; n int;
  tabs text[] := array['contas','categorias','recorrentes','transacoes','transferencias_recorrentes',
    'transferencias','etfs','etf_compras','etf_vendas','etf_dividendos','faturas','familia_pessoas','tarefas',
    'vencimentos','patrimonio_historico','metas','meta_movimentos','ferias_direito','eventos',
    'contadores','tarifarios','precos_tarifario','leituras','faturas_consumo','metas_consumo','eventos_casa',
    'compras','carros','carro_prazos','carro_registos'];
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
