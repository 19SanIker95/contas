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
