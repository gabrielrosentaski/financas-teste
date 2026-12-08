-- ============================================================
--  CONTROLE FINANCEIRO — cadastro com código de convite
--  Cole TUDO no Supabase: menu SQL Editor → New query → Run.
--  Pode rodar de novo quando quiser (para trocar o código, por exemplo).
--
--  Com o cadastro aberto, qualquer pessoa com o app poderia criar uma conta.
--  Este arquivo faz o banco só aceitar quem digitar o código do convite.
--  Quem já tem conta não é afetado.
-- ============================================================

-- 1) TROQUE O CÓDIGO AQUI, entre as aspas simples (maiúsculas e minúsculas não importam).
--    Deixe vazio ('') para aceitar qualquer pessoa sem código.
create table if not exists public.convite (
  id      int primary key default 1 check (id = 1),
  codigo  text not null default ''
);
insert into public.convite (id, codigo) values (1, 'TROQUE-ESTE-CODIGO')
  on conflict (id) do update set codigo = excluded.codigo;

-- Ninguém lê o código pelo app (nem logado)
alter table public.convite enable row level security;
revoke all on public.convite from anon, authenticated;

-- 2) A cada conta nova, confere o código que a pessoa digitou no app
create or replace function public.conferir_convite()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  certo text;
begin
  select codigo into certo from public.convite where id = 1;
  if coalesce(btrim(certo), '') = '' then
    return new;                                   -- sem código: aceita todo mundo
  end if;
  if lower(btrim(coalesce(new.raw_user_meta_data ->> 'convite', ''))) <> lower(btrim(certo)) then
    raise exception 'Codigo do convite errado';
  end if;
  return new;
end;
$$;

drop trigger if exists conferir_convite on auth.users;
create trigger conferir_convite
  before insert on auth.users
  for each row execute function public.conferir_convite();
