-- ============================================================
--  CONTROLE FINANCEIRO — subcategoria nas compras do cartão
--  Cole no Supabase: menu SQL Editor → New query → Run.
--  Pode rodar mais de uma vez: não apaga nem muda nada do que já existe.
--  As compras que já estão no app ficam "(sem subcategoria)" até você escolher.
-- ============================================================

alter table public.cartao add column if not exists subcategoria text not null default '';

-- avisa o Supabase para enxergar a coluna nova na hora
notify pgrst, 'reload schema';
