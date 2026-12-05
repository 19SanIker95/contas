-- Dados de exemplo para a CONTA DE CONVIDADO
-- Supabase: SQL Editor > New query > Run   (corre DEPOIS do setup-v14.sql)
--
-- ATENÇÃO: este script APAGA todos os dados da conta indicada em v_email e volta a criá-los.
-- Usa SÓ o email da conta de convidado, nunca o da tua conta pessoal.
-- Podes voltar a correr o script sempre que quiseres repor o estado inicial.
-- As datas são relativas a hoje, por isso os dados aparecem sempre "frescos".
-- Não cria definições de alertas: a conta de convidado nunca envia emails nem notificações.

do $$
declare
  v_email text := 'COLOCA_AQUI_O_EMAIL_DO_CONVIDADO';   -- <<< altera esta linha

  u uuid; c1 uuid; c2 uuid; r1 uuid; r2 uuid; tr uuid; e1 uuid; e2 uuid; e3 uuid;
  m0 date := date_trunc('month', current_date)::date;   -- 1.º dia do mês atual
  d date;
begin
  select id into u from auth.users where lower(email) = lower(v_email);
  if u is null then
    raise exception 'Não existe nenhum utilizador com o email "%". Cria-o em Authentication > Users e altera v_email no topo do script.', v_email;
  end if;

  -- ---------- limpar (ordem respeita as dependências) ----------
  delete from public.eventos                    where user_id = u;
  delete from public.familia_pessoas            where user_id = u;
  delete from public.faturas                    where user_id = u;
  delete from public.vencimentos                where user_id = u;
  delete from public.meta_movimentos            where user_id = u;
  delete from public.metas                      where user_id = u;
  delete from public.patrimonio_historico       where user_id = u;
  delete from public.tarefas                    where user_id = u;
  delete from public.alertas_config             where user_id = u;
  delete from public.etf_compras                where user_id = u;
  delete from public.etfs                       where user_id = u;
  delete from public.transferencias             where user_id = u;
  delete from public.transferencias_recorrentes where user_id = u;
  delete from public.transacoes                 where user_id = u;
  delete from public.recorrentes                where user_id = u;
  delete from public.categorias                 where user_id = u;
  delete from public.contas                     where user_id = u;

  -- ---------- contas ----------
  insert into public.contas (user_id, nome, saldo_inicial) values (u, 'Conta principal', 1200) returning id into c1;
  insert into public.contas (user_id, nome, saldo_inicial) values (u, 'Poupança', 3000)       returning id into c2;

  -- ---------- categorias e orçamentos ----------
  insert into public.categorias (user_id, tipo, nome, limite) values
    (u,'out','Alimentação',350), (u,'out','Casa',900), (u,'out','Transportes',120),
    (u,'out','Saúde',80),        (u,'out','Lazer',80),  (u,'out','Subscrições',40),
    (u,'out','Outros',null),
    (u,'in','Salário',null),     (u,'in','Outras receitas',null);

  -- ---------- receitas e despesas (8 meses) ----------
  insert into public.transacoes (user_id, tipo, data, descricao, categoria, valor, conta_id)
  select u, x.tipo, dd.dt, x.descricao, x.categoria,
         round(x.base + ((m.n * x.dia) % 7) * x.base * 0.02, 2), c1
  from generate_series(0, 7) as m(n)
  cross join (values
    ('in',  1, 'Salário',       'Salário',      1850.00),
    ('out', 3, 'Renda',         'Casa',          650.00),
    ('out',18, 'Eletricidade',  'Casa',           54.00),
    ('out', 6, 'Supermercado',  'Alimentação',    74.00),
    ('out',13, 'Supermercado',  'Alimentação',    61.00),
    ('out',21, 'Supermercado',  'Alimentação',    82.00),
    ('out', 8, 'Passe mensal',  'Transportes',    40.00),
    ('out',16, 'Combustível',   'Transportes',    45.00),
    ('out',11, 'Farmácia',      'Saúde',          22.00),
    ('out',14, 'Restaurante',   'Lazer',          38.00),
    ('out',24, 'Cinema',        'Lazer',          16.00)
  ) as x(tipo, dia, descricao, categoria, base)
  cross join lateral (select (m0 - make_interval(months => m.n))::date + (x.dia - 1) as dt) dd
  where dd.dt <= current_date;

  insert into public.transacoes (user_id, tipo, data, descricao, categoria, valor, conta_id) values
    (u,'in',  (m0 - interval '1 month')::date + 14, 'Trabalho freelance', 'Outras receitas', 120.00, c1),
    (u,'in',  (m0 - interval '4 month')::date +  9, 'Trabalho freelance', 'Outras receitas', 150.00, c1),
    -- hoje: faz com que o orçamento de Lazer apareça como ultrapassado nos alertas
    (u,'out', current_date, 'Jantar com amigos',    'Lazer', 62.00, c1),
    (u,'out', current_date, 'Bilhetes de concerto', 'Lazer', 28.00, c1);

  -- ---------- registos recorrentes (Netflix e Spotify) ----------
  insert into public.recorrentes (user_id, tipo, descricao, categoria, valor, dia, inicio, conta_id)
    values (u,'out','Netflix','Subscrições',12.99, 5, (m0 - interval '7 months')::date, c1) returning id into r1;
  insert into public.recorrentes (user_id, tipo, descricao, categoria, valor, dia, inicio, conta_id)
    values (u,'out','Spotify','Subscrições', 6.99,12, (m0 - interval '7 months')::date, c1) returning id into r2;

  insert into public.transacoes (user_id, tipo, data, descricao, categoria, valor, conta_id, recorrente_id)
  select u, 'out', dd.dt, rr.descricao, 'Subscrições', rr.valor, c1, rr.id
  from (values (r1,'Netflix',12.99,5), (r2,'Spotify',6.99,12)) as rr(id, descricao, valor, dia)
  cross join generate_series(0, 7) as m(n)
  cross join lateral (select (m0 - make_interval(months => m.n))::date + (rr.dia - 1) as dt) dd
  where dd.dt <= current_date;

  update public.recorrentes r
     set ultima = (select max(t.data) from public.transacoes t where t.recorrente_id = r.id)
   where r.id in (r1, r2);

  -- ---------- transferências (uma recorrente + uma pontual) ----------
  insert into public.transferencias_recorrentes (user_id, origem, destino, valor, dia, inicio)
    values (u, c1, c2, 200.00, 2, (m0 - interval '7 months')::date) returning id into tr;

  insert into public.transferencias (user_id, origem, destino, valor, data, recorrente_id)
  select u, c1, c2, 200.00, dd.dt, tr
  from generate_series(0, 7) as m(n)
  cross join lateral (select (m0 - make_interval(months => m.n))::date + 1 as dt) dd
  where dd.dt <= current_date;

  update public.transferencias_recorrentes
     set ultima = (select max(data) from public.transferencias where recorrente_id = tr)
   where id = tr;

  insert into public.transferencias (user_id, origem, destino, valor, data)
    values (u, c1, c2, 500.00, current_date - 40);

  -- ---------- ETFs e compras ----------
  insert into public.etfs (user_id, nome, simbolo, politica, preco_atual, preco_em)
    values (u, 'FTSE All-World', 'VGWL.DE', 'dist', 143.80, now()) returning id into e1;
  insert into public.etfs (user_id, nome, simbolo, politica, preco_atual, preco_em)
    values (u, 'S&P 500', 'VUAA.DE', 'acc', 112.60, now()) returning id into e2;
  insert into public.etfs (user_id, nome, politica)                      -- sem preço atual (de propósito)
    values (u, 'Euro Government Bond', 'acc') returning id into e3;

  insert into public.etf_compras (user_id, etf_id, data, quantidade, preco, comissao)
  select u, e1, dd.dt, case when m.n % 2 = 0 then 2 else 1.5 end, round(140 - m.n * 3.2, 4), 1.00
  from generate_series(0, 7) as m(n)
  cross join lateral (select (m0 - make_interval(months => m.n))::date + 9 as dt) dd
  where dd.dt <= current_date;

  insert into public.etf_compras (user_id, etf_id, data, quantidade, preco, comissao)
  select u, e2, dd.dt, 3, round(108 - m.n * 2.4, 4), 0
  from generate_series(1, 7, 2) as m(n)
  cross join lateral (select (m0 - make_interval(months => m.n))::date + 9 as dt) dd
  where dd.dt <= current_date;

  insert into public.etf_compras (user_id, etf_id, data, quantidade, preco, comissao) values
    (u, e3, (m0 - interval '5 months')::date + 19, 25, 98.4000, 0),
    (u, e3, (m0 - interval '2 months')::date + 19, 20, 97.1000, 0);

  -- ---------- tarefas (sem avisos ativos: nada é enviado) ----------
  insert into public.tarefas (user_id, titulo, descricao, itens, prazo, hora, prazo_em, prioridade)
    values (u, 'Compras do supermercado', 'Para o jantar de sábado.',
            '[{"t":"Leite","ok":true},{"t":"Pão","ok":true},{"t":"Ovos","ok":false},{"t":"Fruta","ok":false},{"t":"Queijo","ok":false}]'::jsonb,
            current_date + 1, time '18:00', ((current_date + 1) + time '18:00') at time zone 'Europe/Lisbon', 'normal');
  insert into public.tarefas (user_id, titulo, descricao, prazo, prioridade, aviso_min, avisado_em)
    values (u, 'Renovar o seguro do carro', 'Comparar propostas antes de renovar.', current_date + 6, 'alta', 1440, now());
  insert into public.tarefas (user_id, titulo, descricao, prazo, prioridade)
    values (u, 'Marcar consulta no dentista', 'Ligar de manhã.', current_date - 2, 'alta');
  insert into public.tarefas (user_id, titulo, prioridade)
    values (u, 'Ler um livro este mês', 'baixa');
  insert into public.tarefas (user_id, titulo, prioridade, concluida, concluida_em)
    values (u, 'Pagar o IMI', 'normal', true, now() - interval '3 days');

  -- ---------- contas a pagar ----------
  insert into public.vencimentos (user_id, titulo, valor, data_venc, dia_mes, repete, aviso_dias, avisado_em, categoria, conta_id)
  values
    (u, 'Renda', 650.00, (m0 + interval '1 month')::date, 1, 'mensal', 3, now(), 'Casa', c1),
    (u, 'Eletricidade', 54.30,
        case when m0 + 17 >= current_date then m0 + 17 else (m0 + interval '1 month')::date + 17 end, 18, 'mensal', 1, now(), 'Casa', c1),
    (u, 'Seguro automóvel', 289.00, current_date + 40, extract(day from current_date + 40)::int, 'anual', 7, now(), 'Transportes', c1),
    (u, 'IMI', 312.00, current_date + 90, extract(day from current_date + 90)::int, 'anual', 7, now(), 'Casa', null),
    (u, 'Internet e TV', 44.99, current_date - 2, extract(day from current_date - 2)::int, 'mensal', 0, now(), 'Subscrições', c1);   -- em atraso
  insert into public.vencimentos (user_id, titulo, valor, data_venc, dia_mes, repete, categoria, conta_id, pago, pago_em)
    values (u, 'Água', 18.40, current_date - 10, extract(day from current_date - 10)::int, 'mensal', 'Casa', c1, true, current_date - 10);

  -- ---------- metas de poupança ----------
  with m as (
    insert into public.metas (user_id, nome, objetivo, prazo) values
      (u, 'Férias de verão',    1200.00, current_date + 200),
      (u, 'Fundo de emergência', 5000.00, null),
      (u, 'Portátil novo',       900.00, current_date + 10)
    returning id, nome
  )
  insert into public.meta_movimentos (user_id, meta_id, data, valor)
  select u, m.id, (m0 - make_interval(months => g.n))::date + 4, g.v
  from m
  join (values
    ('Férias de verão',    0, 100), ('Férias de verão',    1, 100), ('Férias de verão',    2, 120), ('Férias de verão',    3, 80), ('Férias de verão', 4, 100),
    ('Fundo de emergência',0, 225), ('Fundo de emergência',1, 225), ('Fundo de emergência',2, 225), ('Fundo de emergência',3, 225),
    ('Fundo de emergência',4, 225), ('Fundo de emergência',5, 225), ('Fundo de emergência',6, 225), ('Fundo de emergência',7, 225),
    ('Portátil novo',      2, 300), ('Portátil novo',      3, 300), ('Portátil novo',      4, 300)
  ) as g(nome, n, v) on g.nome = m.nome
  where (m0 - make_interval(months => g.n))::date + 4 <= current_date;

  -- ---------- faturas (sem ficheiro PDF: o botão PDF não abre nada) ----------
  insert into public.faturas (user_id, ficheiro, nome_original, fornecedor, tipo, categoria, data_fatura, periodo_inicio, periodo_fim,
                              total, iva, consumo, unidade, preco_unitario, numero_fatura, confianca)
  select u, 'demo/' || f.ficheiro, f.ficheiro, f.fornecedor, f.tipo, f.categoria,
         (m0 - make_interval(months => f.n))::date + 14,
         (m0 - make_interval(months => f.n + 1))::date + 14, (m0 - make_interval(months => f.n))::date + 13,
         f.total, round(f.total * 0.18, 2), f.consumo, f.unidade, f.preco, f.numero, 'alta'
  from (values
    ('edp-1.pdf','EDP','luz','Casa',3, round(210 * 0.1650 * 1.06 + 7.5, 2), 210::numeric, 'kWh', 0.16500::numeric, 'FT 2026/101'),
    ('edp-2.pdf','EDP','luz','Casa',2, round(205 * 0.1710 * 1.06 + 7.5, 2), 205::numeric, 'kWh', 0.17100::numeric, 'FT 2026/187'),
    ('edp-3.pdf','EDP','luz','Casa',1, round(198 * 0.1890 * 1.06 + 7.5, 2), 198::numeric, 'kWh', 0.18900::numeric, 'FT 2026/266'),
    ('meo-1.pdf','MEO','telecomunicacoes','Subscrições',3, 39.99, null::numeric, null::text, null::numeric, 'MEO 55012'),
    ('meo-2.pdf','MEO','telecomunicacoes','Subscrições',2, 39.99, null::numeric, null::text, null::numeric, 'MEO 55678'),
    ('meo-3.pdf','MEO','telecomunicacoes','Subscrições',1, 44.99, null::numeric, null::text, null::numeric, 'MEO 56302'),
    ('aguas-1.pdf','Águas do Município','agua','Casa',3, round(9 * 1.62 + 4.2, 2), 9::numeric,  'm³', 1.62000::numeric, 'AG 7741'),
    ('aguas-2.pdf','Águas do Município','agua','Casa',1, round(11 * 1.75 + 4.2, 2), 11::numeric, 'm³', 1.75000::numeric, 'AG 8120')
  ) as f(ficheiro, fornecedor, tipo, categoria, n, total, consumo, unidade, preco, numero);

  -- ---------- calendário familiar (avisado_ocorrencia preenchido: não envia lembretes) ----------
  insert into public.familia_pessoas (user_id, nome, cor) values
    (u, 'Maria', '#c0392b'), (u, 'João', '#2e6fd8'), (u, 'Pais', '#1f8a70');

  insert into public.eventos (user_id, titulo, descricao, data, hora, pessoa_id, tipo, local, repete, aviso_min, avisado_ocorrencia)
  select u, e.titulo, e.descr, current_date + e.dias, e.hora::time,
         (select id from public.familia_pessoas where user_id = u and nome = e.pessoa),
         e.tipo, e.local, e.repete, e.aviso, current_date + e.dias
  from (values
    ('Pediatra',               'Levar o boletim de vacinas', 1,  '10:00', 'Maria', 'consulta',   'Centro de saúde',    'nao',    60),
    ('Natação',                null,                         0,  '17:30', 'João',  'atividade',  'Piscina municipal',  'semanal', 60),
    ('Reunião de pais',        null,                         3,  '18:00', 'Pais',  'escola',     'Escola',             'nao',    15),
    ('Aniversário do João',    null,                         6,  null,    'João',  'aniversario', null,                'anual',  1440),
    ('Dentista',               null,                         12, '09:30', 'Pais',  'consulta',   'Clínica dentária',   'nao',    1440),
    ('Jantar de família',      null,                         0,  null,    null,    'outro',      null,                 'mensal', 0)
  ) as e(titulo, descr, dias, hora, pessoa, tipo, local, repete, aviso);

  raise notice 'Dados de exemplo criados para % (id %).', v_email, u;
end $$;
