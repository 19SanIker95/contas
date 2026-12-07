-- Resumo mensal por email: no dia 1, o mês anterior (receitas, despesas, categorias, património,
-- metas) e as contas a pagar do novo mês. Vai para o email das definições de alertas.

alter table public.alertas_config add column if not exists resumo_mensal boolean not null default true;
alter table public.alertas_config add column if not exists resumo_teste_em timestamptz;

create or replace function public.eur(v numeric)
returns text language sql immutable set search_path = ''
as $$ select case when v is null then '—' else
  (case when v < 0 then '−' else '' end) ||
  replace(replace(replace(to_char(abs(round(v, 2)), 'FM999G999G990D00'), ',', '#'), '.', ','), '#', ' ') || ' €' end $$;

-- Monta o resumo de um utilizador para o mês que começa em ref (dia 1).
create or replace function public.resumo_mensal_conteudo(p_user uuid, ref date, out assunto text, out html text, out txt text)
language plpgsql stable security definer set search_path = 'public'
as $function$
declare
  MESES text[] := array['janeiro','fevereiro','março','abril','maio','junho','julho','agosto','setembro','outubro','novembro','dezembro'];
  fim date := (ref + interval '1 month')::date;            -- 1.º dia do mês seguinte
  ant date := (ref - interval '1 month')::date;
  prox_fim date := (fim + interval '1 month')::date;
  nome_mes text := MESES[extract(month from ref)::int] || ' de ' || extract(year from ref)::int;
  rec numeric; des numeric; des_ant numeric; r record; h text := ''; t text := '';
  p1 numeric; p0 numeric; n int; tot numeric;
  ROW text := '<tr><td style="padding:6px 0;border-top:1px solid #e3e9e5">%s</td><td style="padding:6px 0;border-top:1px solid #e3e9e5;text-align:right;white-space:nowrap">%s</td></tr>';
  H2 text := '<h3 style="margin:22px 0 6px;font-size:15px">%s</h3>';
begin
  select coalesce(sum(valor) filter (where tipo = 'in'), 0), coalesce(sum(valor) filter (where tipo = 'out'), 0)
    into rec, des from transacoes where user_id = p_user and data >= ref and data < fim;
  select coalesce(sum(valor), 0) into des_ant from transacoes where user_id = p_user and tipo = 'out' and data >= ant and data < ref;

  assunto := 'Resumo de ' || nome_mes;
  h := '<div style="font-family:Arial,sans-serif;max-width:560px;margin:auto;padding:24px;border:1px solid #cdd8d2;border-radius:12px;color:#17262f">'
    || '<p style="margin:0 0 4px;color:#5d6e75;font-size:13px">Resumo mensal</p>'
    || '<h2 style="margin:0 0 14px">' || (upper(left(nome_mes, 1)) || substr(nome_mes, 2)) || '</h2>'
    || '<table style="width:100%;border-collapse:collapse;font-size:15px">'
    || format(ROW, 'Receitas', '<b style="color:#0e7a6b">' || eur(rec) || '</b>')
    || format(ROW, 'Despesas', '<b style="color:#b23a48">' || eur(des) || '</b>')
    || format(ROW, '<b>Saldo do mês</b>', '<b>' || eur(rec - des) || '</b>')
    || '</table>';
  t := (upper(left(nome_mes, 1)) || substr(nome_mes, 2)) || E'\nReceitas: ' || eur(rec) || E'\nDespesas: ' || eur(des) || E'\nSaldo do mês: ' || eur(rec - des);
  if des_ant > 0 then
    h := h || '<p style="margin:8px 0 0;font-size:13px;color:#5d6e75">Despesas ' ||
      (case when des >= des_ant then '+' else '−' end) || round(abs(des / des_ant - 1) * 100) || ' % face ao mês anterior (' || eur(des_ant) || ').</p>';
    t := t || E'\nDespesas ' || (case when des >= des_ant then '+' else '−' end) || round(abs(des / des_ant - 1) * 100) || ' % face ao mês anterior.';
  end if;

  -- Despesas por categoria (com orçamento, se houver)
  n := 0;
  for r in
    select x.categoria, sum(x.valor) v, max(c.limite) lim
    from transacoes x left join categorias c on c.user_id = x.user_id and c.tipo = 'out' and c.nome = x.categoria
    where x.user_id = p_user and x.tipo = 'out' and x.data >= ref and x.data < fim
    group by x.categoria order by 2 desc limit 8
  loop
    if n = 0 then h := h || format(H2, 'Despesas por categoria') || '<table style="width:100%;border-collapse:collapse;font-size:14px">'; t := t || E'\n\nDespesas por categoria:'; end if;
    n := n + 1;
    h := h || format(ROW, esc_html(coalesce(r.categoria, 'Sem categoria')),
      eur(r.v) || case when r.lim > 0 then ' <span style="color:' || case when r.v > r.lim then '#b23a48' else '#5d6e75' end || '">de ' || eur(r.lim) || case when r.v > r.lim then ' (acima)' else '' end || '</span>' else '' end);
    t := t || E'\n- ' || coalesce(r.categoria, 'Sem categoria') || ': ' || eur(r.v) || case when r.lim > 0 then ' de ' || eur(r.lim) else '' end;
  end loop;
  if n > 0 then h := h || '</table>'; end if;

  -- Património (registos diários do menu)
  select contas + etfs into p1 from patrimonio_historico where user_id = p_user and data < fim order by data desc limit 1;
  select contas + etfs into p0 from patrimonio_historico where user_id = p_user and data < ref order by data desc limit 1;
  if p1 is not null then
    h := h || format(H2, 'Património') || '<p style="margin:0;font-size:15px"><b>' || eur(p1) || '</b>'
      || case when p0 is not null then ' <span style="color:' || case when p1 >= p0 then '#0e7a6b' else '#b23a48' end || '">(' || case when p1 >= p0 then '+' else '' end || eur(p1 - p0) || ' no mês)</span>' else '' end || '</p>';
    t := t || E'\n\nPatrimónio: ' || eur(p1) || case when p0 is not null then ' (' || case when p1 >= p0 then '+' else '' end || eur(p1 - p0) || ' no mês)' else '' end;
  end if;

  -- Metas de poupança
  n := 0;
  for r in
    select m.nome, m.objetivo, coalesce(sum(mv.valor), 0) g, coalesce(sum(mv.valor) filter (where mv.data >= ref and mv.data < fim), 0) mes
    from metas m left join meta_movimentos mv on mv.meta_id = m.id
    where m.user_id = p_user group by m.id, m.nome, m.objetivo order by m.criado_em limit 6
  loop
    if n = 0 then h := h || format(H2, 'Metas de poupança') || '<table style="width:100%;border-collapse:collapse;font-size:14px">'; t := t || E'\n\nMetas de poupança:'; end if;
    n := n + 1;
    h := h || format(ROW, esc_html(r.nome) || case when r.mes <> 0 then ' <span style="color:#5d6e75">(' || case when r.mes > 0 then '+' else '' end || eur(r.mes) || ' este mês)</span>' else '' end,
      eur(r.g) || ' de ' || eur(r.objetivo) || ' · ' || least(100, round(r.g / nullif(r.objetivo, 0) * 100)) || ' %');
    t := t || E'\n- ' || r.nome || ': ' || eur(r.g) || ' de ' || eur(r.objetivo);
  end loop;
  if n > 0 then h := h || '</table>'; end if;

  -- Contas a pagar no novo mês (e em atraso)
  select count(*), coalesce(sum(valor), 0) into n, tot from vencimentos where user_id = p_user and not pago and data_venc >= fim and data_venc < prox_fim;
  if n > 0 then
    h := h || format(H2, 'A pagar em ' || MESES[extract(month from fim)::int] || ' (' || eur(tot) || ')') || '<table style="width:100%;border-collapse:collapse;font-size:14px">';
    t := t || E'\n\nA pagar em ' || MESES[extract(month from fim)::int] || ' (' || eur(tot) || '):';
    for r in select titulo, valor, data_venc from vencimentos where user_id = p_user and not pago and data_venc >= fim and data_venc < prox_fim order by data_venc limit 12 loop
      h := h || format(ROW, to_char(r.data_venc, 'DD/MM') || ' · ' || esc_html(r.titulo), case when r.valor is null then 'valor por definir' else eur(r.valor) end);
      t := t || E'\n- ' || to_char(r.data_venc, 'DD/MM') || ' ' || r.titulo || ': ' || case when r.valor is null then 'valor por definir' else eur(r.valor) end;
    end loop;
    h := h || '</table>';
  end if;
  select count(*) into n from vencimentos where user_id = p_user and not pago and data_venc < fim;
  if n > 0 then
    h := h || '<p style="margin:10px 0 0;font-size:14px;color:#b23a48">' || n || ' conta(s) a pagar em atraso.</p>';
    t := t || E'\n' || n || ' conta(s) a pagar em atraso.';
  end if;

  h := h || '<p style="margin:22px 0 0;font-size:12px;color:#5d6e75">Para deixares de receber este resumo, desliga-o no menu da app, em «Resumo mensal por email».</p></div>';
  html := h; txt := t;
end $function$;
revoke execute on function public.resumo_mensal_conteudo(uuid, date) from public, anon, authenticated;

create or replace function public.enviar_resumo(p_user uuid, p_destino text, ref date, exemplo boolean)
returns void language plpgsql security definer set search_path = 'public'
as $function$
declare c record; chave text;
begin
  select decrypted_secret into chave from vault.decrypted_secrets where name = 'resend_api_key';
  if chave is null then raise exception 'Falta a chave do Resend no Vault do Supabase.'; end if;
  select * into c from resumo_mensal_conteudo(p_user, ref);
  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Authorization', 'Bearer ' || chave, 'Content-Type', 'application/json'),
    body := jsonb_build_object('from', 'Resumo mensal <onboarding@resend.dev>', 'to', jsonb_build_array(p_destino),
      'subject', c.assunto || case when exemplo then ' (exemplo)' else '' end, 'html', c.html, 'text', c.txt));
end $function$;
revoke execute on function public.enviar_resumo(uuid, text, date, boolean) from public, anon, authenticated;

-- Cron: dia 1 de cada mês, resumo do mês anterior para quem o tem ligado.
create or replace function public.enviar_resumos_mensais()
returns void language plpgsql security definer set search_path = 'public'
as $function$
declare u record; ref date := (date_trunc('month', now() at time zone 'Europe/Lisbon') - interval '1 month')::date;
begin
  for u in
    select a.user_id, a.email from alertas_config a join auth.users au on au.id = a.user_id
    where a.resumo_mensal and a.email is not null and au.email <> 'usertest@test.com'
  loop
    perform enviar_resumo(u.user_id, u.email, ref, false);
  end loop;
end $function$;
revoke execute on function public.enviar_resumos_mensais() from public, anon, authenticated;

-- Botão «Enviar um exemplo agora» (resumo do mês anterior), no máximo um a cada 5 minutos.
create or replace function public.resumo_exemplo()
returns text language plpgsql security definer set search_path = 'public'
as $function$
declare c record;
begin
  if public.e_convidado() then raise exception 'A conta de convidado não envia emails.'; end if;
  select * into c from alertas_config where user_id = auth.uid();
  if not found or c.email is null then raise exception 'Indica primeiro o teu email nas definições de alertas (To Do List).'; end if;
  if c.resumo_teste_em > now() - interval '5 minutes' then raise exception 'Já enviaste um exemplo há pouco. Tenta daqui a uns minutos.'; end if;
  update alertas_config set resumo_teste_em = now() where user_id = auth.uid();
  perform enviar_resumo(auth.uid(), c.email, (date_trunc('month', now() at time zone 'Europe/Lisbon') - interval '1 month')::date, true);
  return c.email;
end $function$;
revoke execute on function public.resumo_exemplo() from public, anon;
grant execute on function public.resumo_exemplo() to authenticated;

select cron.unschedule('resumo-mensal') where exists (select 1 from cron.job where jobname = 'resumo-mensal');
select cron.schedule('resumo-mensal', '0 8 1 * *', $$select public.enviar_resumos_mensais()$$);
