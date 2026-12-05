-- Calendário familiar: pessoas (com cor), eventos e lembretes por email / ntfy
-- Supabase: SQL Editor > New query > Run  (corre DEPOIS do setup-v14.sql)
-- Usa as mesmas definições de alertas (email + ntfy) e a mesma chave do Resend da To Do List.

create table if not exists public.familia_pessoas (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  nome text not null check (char_length(nome) between 1 and 60),
  cor text not null default '#0e7a6b' check (cor ~ '^#[0-9A-Fa-f]{6}$'),
  criado_em timestamptz not null default now(),
  unique (user_id, nome)
);

create table if not exists public.eventos (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  titulo text not null check (char_length(titulo) between 1 and 200),
  descricao text check (descricao is null or char_length(descricao) <= 2000),
  data date not null,
  hora time,
  pessoa_id uuid references public.familia_pessoas(id) on delete set null,
  tipo text not null default 'outro' check (tipo in ('consulta','atividade','aniversario','escola','reuniao','outro')),
  local text check (local is null or char_length(local) <= 200),
  repete text not null default 'nao' check (repete in ('nao','semanal','mensal','anual')),
  aviso_min integer check (aviso_min is null or aviso_min >= 0),
  avisado_ocorrencia date,           -- última ocorrência para a qual já foi enviado aviso
  criado_em timestamptz not null default now()
);
create index if not exists eventos_user_data_idx on public.eventos (user_id, data);

alter table public.familia_pessoas enable row level security;
alter table public.eventos enable row level security;
drop policy if exists "só as minhas" on public.familia_pessoas;
drop policy if exists "só as minhas" on public.eventos;
create policy "só as minhas" on public.familia_pessoas for all to authenticated
  using (auth.uid() = user_id) with check (auth.uid() = user_id);
create policy "só as minhas" on public.eventos for all to authenticated
  using (auth.uid() = user_id) with check (auth.uid() = user_id);
grant select, insert, update, delete on public.familia_pessoas, public.eventos to authenticated;

create or replace function public.esc_html(s text) returns text
language sql immutable as $$
  select replace(replace(replace(coalesce(s, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;')
$$;

-- Primeira ocorrência de um evento em ou depois de "ref"
create or replace function public.proxima_ocorrencia(d date, r text, ref date) returns date
language plpgsql immutable as $$
declare k int; x date;
begin
  if r = 'nao' or d >= ref then return d; end if;
  if r = 'semanal' then return d + ((ref - d + 6) / 7) * 7; end if;
  if r = 'mensal' then
    k := (extract(year from ref)::int - extract(year from d)::int) * 12
         + extract(month from ref)::int - extract(month from d)::int;
    x := (d + make_interval(months => k))::date;          -- o Postgres ajusta o dia ao fim do mês
    if x < ref then x := (d + make_interval(months => k + 1))::date; end if;
    return x;
  end if;
  k := extract(year from ref)::int - extract(year from d)::int;   -- anual
  x := (d + make_interval(years => k))::date;
  if x < ref then x := (d + make_interval(years => k + 1))::date; end if;
  return x;
end $$;

-- Envio dos avisos (corre todos os minutos)
create or replace function public.enviar_alertas_eventos() returns void
language plpgsql security definer set search_path = public as $$
declare
  e record; c record; chave text; agora timestamp; hoje date; occ date; ts timestamp;
  quando text; tipo_txt text; html text; txt text; idade int; extra text;
begin
  select decrypted_secret into chave from vault.decrypted_secrets where name = 'resend_api_key';
  agora := now() at time zone 'Europe/Lisbon';
  hoje := agora::date;
  for e in
    select ev.*, p.nome as pessoa
    from public.eventos ev left join public.familia_pessoas p on p.id = ev.pessoa_id
    where ev.aviso_min is not null
    order by ev.data limit 500
  loop
    occ := public.proxima_ocorrencia(e.data, e.repete, hoje - 1);
    if e.avisado_ocorrencia is not distinct from occ then continue; end if;
    ts := occ::timestamp + coalesce(e.hora, time '09:00');
    if not (ts - make_interval(mins => e.aviso_min) <= agora and ts > agora - interval '1 day') then continue; end if;

    select * into c from public.alertas_config where user_id = e.user_id;
    if not found or not (c.canal_email or c.canal_push) then continue; end if;

    quando := to_char(occ, 'DD/MM/YYYY') || case when e.hora is not null then ' às ' || to_char(e.hora, 'HH24:MI') else ' (dia todo)' end;
    tipo_txt := case e.tipo when 'consulta' then 'Consulta' when 'atividade' then 'Atividade' when 'aniversario' then 'Aniversário'
                             when 'escola' then 'Escola' when 'reuniao' then 'Reunião' else 'Evento' end;
    idade := case when e.tipo = 'aniversario' and e.repete = 'anual' then extract(year from occ)::int - extract(year from e.data)::int end;
    extra := case when idade > 0 then ' (' || idade || ' anos)' else '' end;

    html := '<div style="font-family:Arial,sans-serif;max-width:520px;margin:auto;padding:24px;border:1px solid #cdd8d2;border-radius:12px;color:#17262f">'
      || '<p style="margin:0 0 4px;color:#5d6e75;font-size:13px">' || tipo_txt || ' · Calendário familiar</p>'
      || '<h2 style="margin:0 0 12px">' || public.esc_html(e.titulo) || public.esc_html(extra) || '</h2>'
      || '<p style="margin:0 0 4px;font-size:16px">Quando: <b>' || quando || '</b></p>'
      || case when e.pessoa is not null then '<p style="margin:0 0 4px;font-size:14px;color:#5d6e75">Para: ' || public.esc_html(e.pessoa) || '</p>' else '' end
      || case when coalesce(e.local, '') <> '' then '<p style="margin:0 0 4px;font-size:14px;color:#5d6e75">Local: ' || public.esc_html(e.local) || '</p>' else '' end
      || case when coalesce(e.descricao, '') <> '' then '<p style="margin:12px 0 0;font-size:15px">' || replace(public.esc_html(e.descricao), E'\n', '<br>') || '</p>' else '' end
      || '</div>';
    txt := tipo_txt || ': ' || e.titulo || extra || E'\nQuando: ' || quando
      || case when e.pessoa is not null then E'\nPara: ' || e.pessoa else '' end
      || case when coalesce(e.local, '') <> '' then E'\nLocal: ' || e.local else '' end
      || case when coalesce(e.descricao, '') <> '' then E'\n\n' || e.descricao else '' end;

    if c.canal_email and c.email is not null and chave is not null then
      perform net.http_post(
        url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || chave, 'Content-Type', 'application/json'),
        body := jsonb_build_object('from', 'Calendário <onboarding@resend.dev>', 'to', jsonb_build_array(c.email),
                 'subject', tipo_txt || ': ' || e.titulo || ' (' || quando || ')', 'text', txt, 'html', html));
    end if;
    if c.canal_push and c.ntfy_topic is not null then
      perform net.http_post(
        url := 'https://ntfy.sh',
        body := jsonb_build_object('topic', c.ntfy_topic, 'title', tipo_txt || ' · ' || coalesce(e.pessoa, 'Família'),
                 'message', e.titulo || extra || ' (' || quando || ')', 'priority', 4,
                 'tags', jsonb_build_array('calendar')));
    end if;
    update public.eventos set avisado_ocorrencia = occ where id = e.id;
  end loop;
end $$;

revoke execute on function public.enviar_alertas_eventos() from public, anon, authenticated;

select cron.unschedule('alertas-eventos') where exists (select 1 from cron.job where jobname = 'alertas-eventos');
select cron.schedule('alertas-eventos', '* * * * *', $$select public.enviar_alertas_eventos()$$);
