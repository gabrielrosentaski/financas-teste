-- ============================================================
--  CONTROLE FINANCEIRO — AVISOS NO CELULAR (tarefas com data e contas pendentes)
--  Cole TUDO no Supabase: menu SQL Editor → New query → Run.
--  Rode DEPOIS do banco.sql e do tarefas-compras.sql.
--  Pode rodar de novo sem problema: não apaga nem muda nenhum lançamento ou tarefa.
--
--  Como funciona: todo dia, no horário que você escolher no app, o banco monta um
--  resumo (tarefas de hoje e atrasadas, contas que vencem hoje, nos próximos dias
--  e as atrasadas) e a função "avisos" manda esse resumo para o celular,
--  mesmo com o app fechado.
-- ============================================================

do $$
begin
  if to_regclass('public.lancamentos') is null then
    raise exception 'Rode antes o arquivo banco.sql (ele cria os lançamentos).';
  end if;
  if to_regclass('public.tarefas') is null then
    raise exception 'Rode antes o arquivo tarefas-compras.sql (ele cria as tarefas).';
  end if;
end $$;

-- O "relógio" do banco (roda a cada minuto) e o envio de pedidos para a função de avisos
create extension if not exists pg_cron;
create extension if not exists pg_net;

-- ---------- aparelhos que recebem os avisos (um por celular/computador) ----------
create table if not exists public.avisos_aparelhos (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users on delete cascade,
  endpoint   text not null check (endpoint like 'https://%'),
  p256dh     text not null,
  auth       text not null,
  aparelho   text not null default '',
  criado_em  timestamptz not null default now(),
  usado_em   timestamptz,
  unique (user_id, endpoint)
);

-- ---------- o que cada pessoa quer receber, e a que horas ----------
create table if not exists public.avisos_preferencias (
  user_id       uuid primary key default auth.uid() references auth.users on delete cascade,
  ligado        boolean not null default true,
  hora          time not null default '08:00',
  fuso          text not null default 'America/Sao_Paulo',
  tarefas       boolean not null default true,      -- tarefas com data de hoje e atrasadas
  contas        boolean not null default true,      -- saídas pendentes (contas a pagar)
  contas_antes  int not null default 1 check (contas_antes between 0 and 15),   -- avisar a conta quantos dias antes de vencer
  receber       boolean not null default false,     -- entradas pendentes (a receber) que caem hoje
  proximo_em    timestamptz,                        -- quando sai o próximo resumo (o banco calcula)
  enviado_em    timestamptz,                        -- quando saiu o último
  atualizado_em timestamptz not null default now()
);
create index if not exists avisos_pref_proximo on public.avisos_preferencias (proximo_em) where proximo_em is not null;

-- ---------- configuração do servidor (só o próprio servidor lê) ----------
create table if not exists public.avisos_config (
  id              int primary key default 1 check (id = 1),
  segredo         text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  url             text,            -- endereço da função avisos (a própria função preenche)
  vapid_publica   text,            -- chaves dos avisos (a própria função cria)
  vapid_privada   jsonb,
  ultimo_pedido   bigint,
  ultima_chamada  timestamptz
);
insert into public.avisos_config (id) values (1) on conflict (id) do nothing;

-- ---------- próximo horário do resumo, depois de um instante ----------
create or replace function public.avisos_proximo(p_hora time, p_fuso text, p_depois timestamptz) returns timestamptz
language plpgsql stable set search_path = public as $$
declare d date := (p_depois at time zone p_fuso)::date; q timestamptz;
begin
  q := (d + p_hora) at time zone p_fuso;
  if q <= p_depois then q := ((d + 1) + p_hora) at time zone p_fuso; end if;
  return q;
end $$;

-- ---------- ao salvar as preferências: confere o fuso e calcula o próximo resumo ----------
create or replace function public.avisos_pref_antes() returns trigger
language plpgsql set search_path = public as $$
begin
  perform now() at time zone new.fuso;       -- erro se o fuso não existir
  if tg_op = 'INSERT' or (new.hora, new.fuso, new.ligado) is distinct from (old.hora, old.fuso, old.ligado) then
    new.proximo_em := case when new.ligado then public.avisos_proximo(new.hora, new.fuso, now()) end;
  end if;
  new.atualizado_em := now();
  return new;
end $$;
drop trigger if exists avisos_pref_antes on public.avisos_preferencias;
create trigger avisos_pref_antes before insert or update on public.avisos_preferencias
  for each row execute function public.avisos_pref_antes();

-- ---------- cada pessoa só vê e mexe nos próprios dados ----------
alter table public.avisos_aparelhos    enable row level security;
alter table public.avisos_preferencias enable row level security;
alter table public.avisos_config       enable row level security;   -- sem regra: só o servidor lê
drop policy if exists dono on public.avisos_aparelhos;
drop policy if exists dono on public.avisos_preferencias;
create policy dono on public.avisos_aparelhos    for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy dono on public.avisos_preferencias for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

revoke all on public.avisos_aparelhos, public.avisos_preferencias, public.avisos_config from anon, authenticated;
grant select, insert, update, delete on public.avisos_aparelhos to authenticated;
grant select, delete on public.avisos_preferencias to authenticated;
grant insert (ligado, hora, fuso, tarefas, contas, contas_antes, receber) on public.avisos_preferencias to authenticated;   -- o horário do próximo, só o banco calcula
grant update (ligado, hora, fuso, tarefas, contas, contas_antes, receber) on public.avisos_preferencias to authenticated;
grant all on public.avisos_aparelhos, public.avisos_preferencias, public.avisos_config to service_role;

-- ---------- valor em reais: 1234.5 -> R$ 1.234,50 ----------
create or replace function public.avisos_reais(v numeric) returns text
language sql immutable as $$
  select 'R$ ' || translate(to_char(coalesce(v, 0), 'FM999,999,990.00'), ',.', '.,')
$$;

-- ---------- o resumo do dia de uma pessoa (título e texto do aviso) ----------
-- p_tudo = true monta o resumo mesmo com tudo desligado (para o botão "Ver o resumo de hoje")
create or replace function public.avisos_resumo(p_user uuid, p_tudo boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  p public.avisos_preferencias; hoje date; linhas text[] := '{}'; partes text[] := '{}';
  n_tar int := 0; n_tar_atr int := 0; n_cont int := 0; n_cont_atr int := 0; n_rec int := 0;
  tot_hoje numeric := 0; abrir text := 'inicio'; r record; t text;
begin
  select * into p from public.avisos_preferencias where user_id = p_user;
  if not found then p.fuso := 'America/Sao_Paulo'; p.tarefas := true; p.contas := true; p.contas_antes := 1; p.receber := false; end if;
  if p_tudo then p.tarefas := true; p.contas := true; end if;
  hoje := (now() at time zone p.fuso)::date;

  -- contas a pagar (saídas pendentes)
  if p.contas then
    for r in
      select l.data, l.valor, nullif(btrim(coalesce(nullif(split_part(coalesce(l.fixo, ''), '@', 1), ''), nullif(l.subcategoria, ''), l.categoria)), '') as nome
        from public.lancamentos l
       where l.user_id = p_user and l.tipo = 'Saída' and btrim(l.status) = 'Pendente'
         and l.data <= hoje + p.contas_antes and l.data >= hoje - 60
       order by l.data, l.valor desc
    loop
      t := coalesce(r.nome, 'Conta') || ' ' || public.avisos_reais(r.valor);
      if r.data < hoje then
        n_cont_atr := n_cont_atr + 1;
        if n_cont_atr <= 3 then linhas := linhas || ('⚠️ Atrasada: ' || t || ' (venceu ' || to_char(r.data, 'DD/MM') || ')'); end if;
      elsif r.data = hoje then
        n_cont := n_cont + 1; tot_hoje := tot_hoje + r.valor;
        if n_cont <= 4 then linhas := linhas || ('💸 Vence hoje: ' || t); end if;
      else
        n_cont := n_cont + 1;
        if n_cont <= 4 then
          linhas := linhas || ('📅 ' || case r.data - hoje when 1 then 'Amanhã' else 'Dia ' || to_char(r.data, 'DD/MM') end || ': ' || t);
        end if;
      end if;
    end loop;
    if n_cont_atr > 3 then linhas := linhas || ('⚠️ … e mais ' || (n_cont_atr - 3) || ' atrasada(s)'); end if;
    if n_cont > 4 then linhas := linhas || ('📅 … e mais ' || (n_cont - 4) || ' conta(s)'); end if;
  end if;

  -- a receber hoje (entradas pendentes)
  if p.receber then
    select count(*), sum(valor) into n_rec, tot_hoje from public.lancamentos
     where user_id = p_user and tipo = 'Entrada' and btrim(status) = 'Pendente' and data = hoje;
    if n_rec > 0 then linhas := linhas || ('💰 A receber hoje: ' || n_rec || ' (' || public.avisos_reais(tot_hoje) || ')'); end if;
  end if;

  -- tarefas com data (hoje e atrasadas)
  if p.tarefas then
    select count(*) filter (where vence = hoje), count(*) filter (where vence < hoje) into n_tar, n_tar_atr
      from public.tarefas where user_id = p_user and not concluida and vence is not null and vence <= hoje and vence >= hoje - 60;
    if n_tar + n_tar_atr > 0 then
      select string_agg(x.titulo, ', ') into t from (
        select btrim(titulo) as titulo from public.tarefas
         where user_id = p_user and not concluida and vence is not null and vence <= hoje and vence >= hoje - 60 and btrim(titulo) <> ''
         order by (vence = hoje) desc, importante desc, vence, ordem limit 4) x;
      linhas := linhas || ('✅ ' || case when n_tar > 0 then n_tar || ' tarefa' || case when n_tar > 1 then 's' else '' end || ' para hoje' else '' end
                               || case when n_tar > 0 and n_tar_atr > 0 then ' e ' else '' end
                               || case when n_tar_atr > 0 then n_tar_atr || ' atrasada' || case when n_tar_atr > 1 then 's' else '' end else '' end
                               || coalesce(': ' || left(t, 140), ''));
    end if;
  end if;

  if n_cont + n_cont_atr > 0 then
    partes := partes || ((n_cont + n_cont_atr) || ' conta' || case when n_cont + n_cont_atr > 1 then 's' else '' end);
  end if;
  if n_tar + n_tar_atr > 0 then
    partes := partes || ((n_tar + n_tar_atr) || ' tarefa' || case when n_tar + n_tar_atr > 1 then 's' else '' end);
  end if;
  if n_rec > 0 then partes := partes || (n_rec || ' a receber'); end if;

  if n_cont + n_cont_atr > 0 and n_tar + n_tar_atr = 0 then abrir := 'pendentes';
  elsif n_tar + n_tar_atr > 0 and n_cont + n_cont_atr = 0 then abrir := 'tarefas'; end if;

  return jsonb_build_object(
    'vazio', coalesce(array_length(linhas, 1), 0) = 0,
    'titulo', case when coalesce(array_length(partes, 1), 0) = 0 then '☀️ Seu dia está livre'
                   else '☀️ Hoje: ' || array_to_string(partes, ', ') end,
    'corpo', case when coalesce(array_length(linhas, 1), 0) = 0 then 'Nenhuma conta para pagar nem tarefa com data para hoje.'
                  else array_to_string(linhas, E'\n') end,
    'abrir', abrir);
end $$;

-- ---------- o relógio: a cada minuto, se alguém tem resumo na hora, chama a função avisos ----------
create or replace function public.avisos_chamar() returns void
language plpgsql security definer set search_path = public as $$
declare c public.avisos_config; pid bigint;
begin
  select * into c from public.avisos_config where id = 1;
  if c.url is null then return; end if;                                    -- a função ainda não foi ligada pelo app
  if not exists (select 1 from public.avisos_preferencias p
                  where p.proximo_em <= now()
                    and exists (select 1 from public.avisos_aparelhos a where a.user_id = p.user_id)) then return; end if;
  select net.http_post(url := c.url, body := '{"acao":"enviar"}'::jsonb,
                       headers := jsonb_build_object('Content-Type', 'application/json', 'x-segredo', c.segredo),
                       timeout_milliseconds := 25000) into pid;
  update public.avisos_config set ultimo_pedido = pid, ultima_chamada = now() where id = 1;
end $$;

-- ---------- para a função: os resumos que estão na hora ----------
create or replace function public.avisos_para_enviar() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.proximo_em), '[]'::jsonb) from (
    select p.user_id, p.proximo_em,
           p.proximo_em < now() - interval '3 hours' as atrasado,
           public.avisos_resumo(p.user_id) as resumo,
           (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth)), '[]'::jsonb)
              from public.avisos_aparelhos s where s.user_id = p.user_id) as aparelhos
      from public.avisos_preferencias p
     where p.proximo_em <= now() and p.ligado
       and exists (select 1 from public.avisos_aparelhos a where a.user_id = p.user_id)
     order by p.proximo_em
     limit 300) x
$$;

-- ---------- para a função: marcar como enviado e agendar o de amanhã ----------
create or replace function public.avisos_marcar(p_users uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update public.avisos_preferencias p
     set enviado_em = now(),
         proximo_em = public.avisos_proximo(p.hora, p.fuso, greatest(now(), p.proximo_em))
   where p.user_id = any(p_users);
  get diagnostics n = row_count;
  return n;
end $$;

-- ---------- para o app: o relógio está funcionando? ----------
create or replace function public.avisos_estado() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c public.avisos_config; r record; tem_relogio boolean := false;
begin
  if auth.uid() is null then return null; end if;
  select * into c from public.avisos_config where id = 1;
  begin
    select exists (select 1 from cron.job where jobname = 'avisos-celular') into tem_relogio;
  exception when others then tem_relogio := false;
  end;
  begin
    select status_code, left(coalesce(error_msg, content, ''), 300) as txt into r from net._http_response where id = c.ultimo_pedido;
  exception when others then r := null;
  end;
  return jsonb_build_object(
    'relogio', tem_relogio,
    'funcao_ligada', c.url is not null,
    'ultima_chamada', c.ultima_chamada,
    'ultimo_status', case when r is null then null else r.status_code end,
    'ultimo_texto', case when r is null then null else r.txt end,
    'aparelhos', (select count(*) from public.avisos_aparelhos where user_id = auth.uid()),
    'proximo', (select proximo_em from public.avisos_preferencias where user_id = auth.uid()),
    'enviado', (select enviado_em from public.avisos_preferencias where user_id = auth.uid()));
end $$;

revoke execute on function public.avisos_chamar(), public.avisos_para_enviar(), public.avisos_marcar(uuid[]), public.avisos_resumo(uuid, boolean) from public, anon, authenticated;
grant execute on function public.avisos_para_enviar(), public.avisos_marcar(uuid[]), public.avisos_resumo(uuid, boolean) to service_role;
revoke execute on function public.avisos_estado() from public, anon;
grant execute on function public.avisos_estado() to authenticated;

-- ---------- liga o relógio (e uma faxina diária do histórico dele) ----------
do $$
begin
  if exists (select 1 from cron.job where jobname = 'avisos-celular') then perform cron.unschedule('avisos-celular'); end if;
  perform cron.schedule('avisos-celular', '* * * * *', 'select public.avisos_chamar()');
  if exists (select 1 from cron.job where jobname = 'avisos-faxina') then perform cron.unschedule('avisos-faxina'); end if;
  perform cron.schedule('avisos-faxina', '23 4 * * *', $f$delete from cron.job_run_details where end_time < now() - interval '3 days'$f$);
end $$;

-- avisa o Supabase para enxergar as tabelas novas na hora
notify pgrst, 'reload schema';
