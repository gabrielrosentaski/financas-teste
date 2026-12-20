-- ============================================================
--  CONTROLE FINANCEIRO — Tarefas do dia e Lista de compras
--  Cole no Supabase: menu SQL Editor → New query → Run.
--  Pode rodar mais de uma vez: não apaga nem muda nada do que já existe.
--  Enquanto não rodar, o app guarda as tarefas e a lista só no aparelho
--  e manda tudo para o banco sozinho depois que as tabelas existirem.
-- ============================================================

-- Tarefas (como o Microsoft To Do: Meu dia, Importantes, Planejadas e listas)
create table if not exists public.tarefas (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid not null default auth.uid() references auth.users on delete cascade,
  titulo         text not null default '',
  nota           text not null default '',
  lista          text not null default '',        -- '' = lista "Tarefas"
  meu_dia        date,                            -- dia em que foi posta em "Meu dia"
  importante     boolean not null default false,
  vence          date,
  repetir        text not null default '' check (repetir in ('', 'dia', 'util', 'semana', 'mes', 'ano')),
  passos         jsonb not null default '[]',     -- [{"t":"texto","ok":false}]
  concluida      boolean not null default false,
  concluida_em   timestamptz,
  ordem          double precision not null default 0,
  criado_em      timestamptz not null default now(),
  atualizado_em  timestamptz not null default now()
);
create index if not exists tarefas_user on public.tarefas (user_id, concluida);

-- Lista de compras: o que está na lista agora e a memória do que você já comprou
create table if not exists public.compras (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid not null default auth.uid() references auth.users on delete cascade,
  nome           text not null default '',
  qtd            text not null default '',
  secao          text not null default '',
  na_lista       boolean not null default true,   -- false = fica só na memória ("Já comprei antes")
  comprado       boolean not null default false,  -- riscado no mercado
  vezes          int not null default 1,          -- quantas vezes entrou na lista
  criado_em      timestamptz not null default now(),
  atualizado_em  timestamptz not null default now()
);
create index if not exists compras_user on public.compras (user_id, na_lista);
-- preço pago (no carrinho), preços das compras anteriores e data para comprar
alter table public.compras add column if not exists preco      numeric(12,2);
alter table public.compras add column if not exists precos     jsonb not null default '[]';   -- [{"d":"2026-12-20","v":5.49,"q":"2 un"}]
alter table public.compras add column if not exists comprar_em date;

-- Cada pessoa só vê e mexe nos próprios dados
alter table public.tarefas enable row level security;
alter table public.compras enable row level security;
drop policy if exists dono on public.tarefas;
drop policy if exists dono on public.compras;
create policy dono on public.tarefas for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy dono on public.compras for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
grant select, insert, update, delete on public.tarefas, public.compras to authenticated;

-- avisa o Supabase para enxergar as tabelas novas na hora
notify pgrst, 'reload schema';
