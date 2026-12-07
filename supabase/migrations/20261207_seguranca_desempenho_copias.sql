-- Segurança, desempenho e cópias de segurança automáticas (7 dez 2026)
-- Pode ser corrido mais do que uma vez sem estragar nada.

------------------------------------------------------------------
-- 1. Funções que não deviam ser chamadas pela API
------------------------------------------------------------------
-- rls_auto_enable é a função de um event trigger: nunca precisa de ser chamada via /rpc.
revoke execute on function public.rls_auto_enable() from public, anon, authenticated;
-- teste_alerta: só para utilizadores com sessão iniciada (o convidado é bloqueado lá dentro).
revoke execute on function public.teste_alerta() from public, anon;

-- search_path fixo (aviso do Supabase "Function Search Path Mutable")
alter function public.esc_html(text) set search_path = '';
alter function public.proxima_ocorrencia(date, text, date) set search_path = '';
alter function public.valida_leitura() set search_path = '';

------------------------------------------------------------------
-- 2. Conta de convidado: não pode configurar nem enviar alertas
--    (a palavra-passe é pública, qualquer pessoa podia usá-la para enviar spam)
------------------------------------------------------------------
create or replace function public.e_convidado()
returns boolean language sql stable set search_path = ''
as $$ select coalesce(auth.jwt() ->> 'email', '') = 'usertest@test.com' $$;

drop policy if exists "convidado sem alertas" on public.alertas_config;
create policy "convidado sem alertas" on public.alertas_config as restrictive
  for all to authenticated
  using (not (select public.e_convidado()))
  with check (not (select public.e_convidado()));

delete from public.alertas_config a using auth.users u
  where u.id = a.user_id and u.email = 'usertest@test.com';

create or replace function public.teste_alerta()
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare c record; chave text;
begin
  if public.e_convidado() then raise exception 'A conta de convidado não envia alertas.'; end if;
  select * into c from public.alertas_config where user_id = auth.uid();
  if not found then raise exception 'Guarda primeiro as definições de alertas.'; end if;
  select decrypted_secret into chave from vault.decrypted_secrets where name = 'resend_api_key';
  if c.canal_email and c.email is not null then
    if chave is null then raise exception 'Falta a chave do Resend no Vault do Supabase.'; end if;
    perform net.http_post(
      url := 'https://api.resend.com/emails',
      headers := jsonb_build_object('Authorization', 'Bearer ' || chave, 'Content-Type', 'application/json'),
      body := jsonb_build_object('from', 'To Do <onboarding@resend.dev>', 'to', jsonb_build_array(c.email),
               'subject', 'Teste de alerta', 'text', 'Se estás a ler isto, os alertas por email estão a funcionar.'));
  end if;
  if c.canal_push and c.ntfy_topic is not null then
    perform net.http_post(
      url := 'https://ntfy.sh',
      body := jsonb_build_object('topic', c.ntfy_topic, 'title', 'Teste de alerta',
               'message', 'Os alertas no telemóvel estão a funcionar.', 'priority', 4));
  end if;
end $function$;
revoke execute on function public.teste_alerta() from public, anon;
grant execute on function public.teste_alerta() to authenticated;

------------------------------------------------------------------
-- 3. Políticas RLS: auth.uid() avaliado uma vez por consulta (e não por linha)
--    e só para utilizadores com sessão iniciada
------------------------------------------------------------------
do $$
declare r record;
begin
  for r in select * from pg_policies
           where schemaname = 'public' and policyname <> 'convidado sem alertas'
  loop
    execute format('alter policy %I on public.%I to authenticated %s %s',
      r.policyname, r.tablename,
      case when r.qual is not null
           then 'using (' || replace(replace(r.qual, '(select auth.uid())', 'auth.uid()'), 'auth.uid()', '(select auth.uid())') || ')' else '' end,
      case when r.with_check is not null
           then 'with check (' || replace(replace(r.with_check, '(select auth.uid())', 'auth.uid()'), 'auth.uid()', '(select auth.uid())') || ')' else '' end);
  end loop;
end $$;

------------------------------------------------------------------
-- 4. Índices nas chaves estrangeiras
------------------------------------------------------------------
create index if not exists contadores_user_id_idx on public.contadores (user_id);
create index if not exists etf_compras_etf_id_idx on public.etf_compras (etf_id);
create index if not exists etf_compras_user_id_idx on public.etf_compras (user_id);
create index if not exists eventos_pessoa_id_idx on public.eventos (pessoa_id);
create index if not exists eventos_casa_user_id_idx on public.eventos_casa (user_id);
create index if not exists faturas_transacao_id_idx on public.faturas (transacao_id);
create index if not exists faturas_consumo_contador_id_idx on public.faturas_consumo (contador_id);
create index if not exists faturas_consumo_user_id_idx on public.faturas_consumo (user_id);
create index if not exists ferias_direito_user_id_idx on public.ferias_direito (user_id);
create index if not exists leituras_user_id_idx on public.leituras (user_id);
create index if not exists meta_movimentos_meta_id_idx on public.meta_movimentos (meta_id);
create index if not exists metas_user_id_idx on public.metas (user_id);
create index if not exists metas_consumo_contador_id_idx on public.metas_consumo (contador_id);
create index if not exists metas_consumo_user_id_idx on public.metas_consumo (user_id);
create index if not exists precos_tarifario_tarifario_id_idx on public.precos_tarifario (tarifario_id);
create index if not exists precos_tarifario_user_id_idx on public.precos_tarifario (user_id);
create index if not exists recorrentes_conta_id_idx on public.recorrentes (conta_id);
create index if not exists recorrentes_user_id_idx on public.recorrentes (user_id);
create index if not exists tarifarios_contador_id_idx on public.tarifarios (contador_id);
create index if not exists tarifarios_user_id_idx on public.tarifarios (user_id);
create index if not exists transacoes_conta_id_idx on public.transacoes (conta_id);
create index if not exists transferencias_destino_idx on public.transferencias (destino);
create index if not exists transferencias_origem_idx on public.transferencias (origem);
create index if not exists transferencias_user_id_idx on public.transferencias (user_id);
create index if not exists transferencias_recorrentes_destino_idx on public.transferencias_recorrentes (destino);
create index if not exists transferencias_recorrentes_origem_idx on public.transferencias_recorrentes (origem);
create index if not exists transferencias_recorrentes_user_id_idx on public.transferencias_recorrentes (user_id);
create index if not exists vencimentos_conta_id_idx on public.vencimentos (conta_id);
create index if not exists vencimentos_transacao_id_idx on public.vencimentos (transacao_id);

------------------------------------------------------------------
-- 5. Alertas de vencimentos: chegam às 09:00, chega verificar a cada 5 minutos
------------------------------------------------------------------
select cron.alter_job(jobid, schedule := '*/5 * * * *')
  from cron.job where jobname = 'alertas-vencimentos';

------------------------------------------------------------------
-- 6. Cópia de segurança semanal por email
--    Mesmo formato do botão «Descarregar cópia (JSON)»: o ficheiro pode ser
--    restaurado na app com «Restaurar de um ficheiro…».
--    Vai para o email guardado nas definições de alertas (To Do List).
------------------------------------------------------------------
create or replace function public.enviar_copias_seguranca()
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare
  u record; t text; j jsonb; tabelas jsonb; chave text; ficheiro text; n int;
  tabs text[] := array['contas','categorias','recorrentes','transacoes','transferencias_recorrentes',
    'transferencias','etfs','etf_compras','faturas','tarefas','vencimentos','patrimonio_historico',
    'metas','meta_movimentos','familia_pessoas','ferias_direito','eventos',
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

select cron.unschedule('copia-seguranca-semanal') where exists (select 1 from cron.job where jobname = 'copia-seguranca-semanal');
select cron.schedule('copia-seguranca-semanal', '0 7 * * 0', $$select public.enviar_copias_seguranca()$$);
