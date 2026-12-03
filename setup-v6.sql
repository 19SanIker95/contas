-- Executa DEPOIS dos anteriores. Supabase: SQL Editor > New query > Run

create table public.faturas (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  ficheiro text not null,
  nome_original text,
  fornecedor text,
  tipo text not null default 'outro',
  categoria text,
  data_fatura date not null,
  periodo_inicio date,
  periodo_fim date,
  total numeric(12,2),
  iva numeric(12,2),
  consumo numeric(14,3),
  unidade text,
  preco_unitario numeric(14,5),
  numero_fatura text,
  confianca text,
  transacao_id uuid references public.transacoes(id) on delete set null,
  criado_em timestamptz not null default now()
);
create index faturas_user_data_idx on public.faturas (user_id, data_fatura);

alter table public.faturas enable row level security;
create policy "faturas: so as minhas" on public.faturas
  for all to authenticated using (auth.uid() = user_id) with check (auth.uid() = user_id);
grant select, insert, update, delete on public.faturas to authenticated;

-- Pasta privada para os PDFs: cada utilizador so acede aos seus (pasta = id do utilizador)
insert into storage.buckets (id, name, public) values ('faturas', 'faturas', false)
  on conflict (id) do nothing;

create policy "faturas: ler os meus ficheiros" on storage.objects
  for select to authenticated
  using (bucket_id = 'faturas' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "faturas: enviar os meus ficheiros" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'faturas' and (storage.foldername(name))[1] = auth.uid()::text);
create policy "faturas: apagar os meus ficheiros" on storage.objects
  for delete to authenticated
  using (bucket_id = 'faturas' and (storage.foldername(name))[1] = auth.uid()::text);
