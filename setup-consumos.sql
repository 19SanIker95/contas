-- =====================================================================
--  Consumos da casa (consumos.html) — corre no SQL Editor do Supabase.
--  Se já correste as partes 1 e 2, corre só a parte 3.
-- =====================================================================

-- ======================= PARTE 1: tabelas ===========================

-- ---------- Contadores ----------
create table public.contadores (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  tipo          text not null check (tipo in ('luz', 'gas', 'agua')),
  nome          text not null,                      -- ex.: "Luz casa"
  unidade       text not null check (unidade in ('kWh', 'm3')),
  fornecedor    text,
  num_cliente   text,
  codigo_ponto  text,                               -- CPE (luz) / CUI (gás) / nº contador (água)
  ativo         boolean not null default true,
  criado_em     timestamptz not null default now()
);

-- ---------- Tarifários (com histórico: os preços mudam) ----------
create table public.tarifarios (
  id                 uuid primary key default gen_random_uuid(),
  user_id            uuid not null default auth.uid() references auth.users(id) on delete cascade,
  contador_id        uuid not null references public.contadores(id) on delete cascade,
  nome               text not null,                 -- ex.: "Gás regulado — escalão 1"
  modo_calculo       text not null default 'simples'
                     check (modo_calculo in ('simples', 'escaloes')),  -- água usa escalões
  termo_fixo_dia     numeric(10,5) not null default 0, -- € / dia (potência, disponibilidade…)
  fator_conversao    numeric(10,5),                 -- gás: kWh por m³ (vem na fatura)
  taxas_fixas_mes    numeric(10,2) not null default 0, -- ex.: taxas da água/saneamento/resíduos
  iva_percent        numeric(5,2) not null default 23,
  data_inicio        date not null,
  data_fim           date,                          -- null = em vigor
  check (data_fim is null or data_fim >= data_inicio)
);

-- Preço por unidade. Tarifário simples: 1 linha. Água: 1 linha por escalão.
create table public.precos_tarifario (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  tarifario_id   uuid not null references public.tarifarios(id) on delete cascade,
  escalao_min    numeric(10,3) not null default 0,  -- m³/mês (só água)
  escalao_max    numeric(10,3),                     -- null = sem limite
  preco_unidade  numeric(10,5) not null             -- € por kWh ou por m³ (sem IVA)
);

-- ---------- Leituras ----------
create table public.leituras (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  contador_id   uuid not null references public.contadores(id) on delete cascade,
  data_hora     timestamptz not null default now(),
  valor         numeric(12,3) not null check (valor >= 0),
  foto_path     text,                               -- caminho no Storage (bucket "contadores")
  nota          text,
  unique (contador_id, data_hora)
);
create index on public.leituras (contador_id, data_hora);

-- ---------- Ligação às faturas (Gestor de despesas e faturas) ----------
create table public.faturas_consumo (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid not null default auth.uid() references auth.users(id) on delete cascade,
  contador_id      uuid not null references public.contadores(id) on delete cascade,
  fatura_id        uuid,                            -- FK para a tabela de faturas do gestor
  periodo_inicio   date not null,
  periodo_fim      date not null,
  leitura_fornecedor numeric(12,3),                 -- leitura usada na fatura
  por_estimativa   boolean not null default false,
  valor_real       numeric(10,2) not null,
  valor_estimado   numeric(10,2)                    -- calculado pela app
);

-- ---------- Eventos (marcadores no gráfico) e metas ----------
create table public.eventos_casa (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  data        date not null,
  descricao   text not null                         -- ex.: "Comprámos máquina de secar"
);

create table public.metas_consumo (
  id            uuid primary key default gen_random_uuid(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  contador_id   uuid not null references public.contadores(id) on delete cascade,
  descricao     text,
  reducao_pct   numeric(5,2) not null,              -- ex.: 10 = menos 10%
  data_inicio   date not null,
  data_fim      date not null
);

-- ---------- Vista: consumo entre leituras consecutivas ----------
create view public.v_consumos with (security_invoker = true) as
select
  l.id,
  l.user_id,
  l.contador_id,
  l.data_hora,
  l.valor,
  l.valor - lag(l.valor) over w                              as consumo,
  extract(epoch from l.data_hora - lag(l.data_hora) over w) / 86400.0 as dias,
  (l.valor - lag(l.valor) over w)
    / nullif(extract(epoch from l.data_hora - lag(l.data_hora) over w) / 86400.0, 0)
                                                             as consumo_dia
from public.leituras l
window w as (partition by l.contador_id order by l.data_hora);

-- ---------- RLS: cada utilizador só vê o que é seu ----------
do $$
declare t text;
begin
  foreach t in array array['contadores','tarifarios','precos_tarifario','leituras',
                           'faturas_consumo','eventos_casa','metas_consumo']
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format($p$create policy "dono_select" on public.%I for select using (user_id = auth.uid())$p$, t);
    execute format($p$create policy "dono_insert" on public.%I for insert with check (user_id = auth.uid())$p$, t);
    execute format($p$create policy "dono_update" on public.%I for update using (user_id = auth.uid()) with check (user_id = auth.uid())$p$, t);
    execute format($p$create policy "dono_delete" on public.%I for delete using (user_id = auth.uid())$p$, t);
  end loop;
end $$;

-- ---------- Validação: leitura não pode ser menor que a anterior ----------
create or replace function public.valida_leitura() returns trigger
language plpgsql as $$
declare anterior numeric;
begin
  select valor into anterior
  from public.leituras
  where contador_id = new.contador_id and data_hora < new.data_hora
  order by data_hora desc limit 1;

  if anterior is not null and new.valor < anterior then
    raise exception 'Leitura (%) inferior à anterior (%)', new.valor, anterior;
  end if;
  return new;
end $$;

create trigger trg_valida_leitura
before insert or update on public.leituras
for each row execute function public.valida_leitura();

-- ================= PARTE 2: fotos (bucket privado "contadores") =================
-- Cria primeiro o bucket "contadores" (privado) em Storage.
create policy "fotos_select" on storage.objects for select
  using (bucket_id = 'contadores' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "fotos_insert" on storage.objects for insert
  with check (bucket_id = 'contadores' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "fotos_delete" on storage.objects for delete
  using (bucket_id = 'contadores' and (storage.foldername(name))[1] = auth.uid()::text);

-- ================= PARTE 3: tarifas por m³ extra (saneamento da água) ==========
alter table public.tarifarios add column if not exists extra_unidade numeric(10,5) not null default 0;

-- ================= PARTE 4: luz com 3 registos (1.8.1, 1.8.2, 1.8.3) ============
alter table public.leituras add column if not exists parciais jsonb;

-- ================= PARTE 5: lembretes de leitura (email / ntfy) ==================
-- Usa as mesmas definições de alertas (alertas_config) e a chave do Resend da To Do List.
alter table public.contadores add column if not exists lembrete_dias  int[];             -- dias do mês, ex.: {17,20}
alter table public.contadores add column if not exists lembrete_hora  time not null default '09:00';
alter table public.contadores add column if not exists lembrete_nota  text;              -- ex.: janela da EDP
alter table public.contadores add column if not exists lembrete_ultimo date;             -- último dia em que avisou

create or replace function public.enviar_lembretes_leituras() returns void
language plpgsql security definer set search_path = public as $$
declare
  k record; c record; chave text; agora timestamp; hoje date; primeiro int; desde timestamptz;
  titulo text; txt text; html text;
begin
  select decrypted_secret into chave from vault.decrypted_secrets where name = 'resend_api_key';
  agora := now() at time zone 'Europe/Lisbon';
  hoje := agora::date;
  for k in
    select * from public.contadores
    where ativo and lembrete_dias is not null
      and extract(day from hoje)::int = any(lembrete_dias)
      and agora::time >= lembrete_hora
      and lembrete_ultimo is distinct from hoje
  loop
    -- Se já houve leitura desde o primeiro lembrete deste mês, não volta a avisar.
    select min(d) into primeiro from unnest(k.lembrete_dias) d;
    desde := (date_trunc('month', hoje) + make_interval(days => primeiro - 1)) at time zone 'Europe/Lisbon';
    if exists (select 1 from public.leituras l where l.contador_id = k.id and l.data_hora >= desde) then
      update public.contadores set lembrete_ultimo = hoje where id = k.id; continue;
    end if;

    select * into c from public.alertas_config where user_id = k.user_id;
    if not found or not (c.canal_email or c.canal_push) then continue; end if;

    titulo := 'Leitura do contador: ' || k.nome;
    txt := 'Está na altura de fazer a leitura do contador «' || k.nome || '» e registá-la em Consumos da casa.'
        || case when coalesce(k.lembrete_nota, '') <> '' then E'\n\n' || k.lembrete_nota else '' end;
    html := '<div style="font-family:Arial,sans-serif;max-width:520px;margin:auto;padding:24px;border:1px solid #cdd8d2;border-radius:12px;color:#17262f">'
      || '<p style="margin:0 0 4px;color:#5d6e75;font-size:13px">Consumos da casa</p>'
      || '<h2 style="margin:0 0 12px">' || public.esc_html(titulo) || '</h2>'
      || '<p style="margin:0;font-size:15px">Está na altura de fazer a leitura e registá-la na app.</p>'
      || case when coalesce(k.lembrete_nota, '') <> '' then '<p style="margin:12px 0 0;font-size:15px"><b>' || public.esc_html(k.lembrete_nota) || '</b></p>' else '' end
      || '</div>';

    if c.canal_email and c.email is not null and chave is not null then
      perform net.http_post(
        url := 'https://api.resend.com/emails',
        headers := jsonb_build_object('Authorization', 'Bearer ' || chave, 'Content-Type', 'application/json'),
        body := jsonb_build_object('from', 'Consumos <onboarding@resend.dev>', 'to', jsonb_build_array(c.email),
                 'subject', titulo, 'text', txt, 'html', html));
    end if;
    if c.canal_push and c.ntfy_topic is not null then
      perform net.http_post(
        url := 'https://ntfy.sh',
        body := jsonb_build_object('topic', c.ntfy_topic, 'title', titulo,
                 'message', 'Faz a leitura e regista-a na app.' || case when coalesce(k.lembrete_nota, '') <> '' then ' ' || k.lembrete_nota else '' end,
                 'priority', 4, 'tags', jsonb_build_array('bar_chart')));
    end if;
    update public.contadores set lembrete_ultimo = hoje where id = k.id;
  end loop;
end $$;

revoke execute on function public.enviar_lembretes_leituras() from public, anon, authenticated;

select cron.unschedule('lembretes-leituras') where exists (select 1 from cron.job where jobname = 'lembretes-leituras');
select cron.schedule('lembretes-leituras', '*/15 * * * *', $$select public.enviar_lembretes_leituras()$$);

-- Gás natural: avisar nos dias 17 e 20 (a EDP aceita a leitura entre os dias 18 e 23).
update public.contadores
   set lembrete_dias = '{17,20}',
       lembrete_nota = 'Comunica a leitura do gás à EDP entre os dias 18 e 23.'
 where tipo = 'gas' and lembrete_dias is null;
