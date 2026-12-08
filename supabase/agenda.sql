-- ============================================================
--  CONTROLE FINANCEIRO — AGENDA com avisos no celular (versão de teste)
--  Cole TUDO no Supabase: menu SQL Editor → New query → Run.
--  Rode DEPOIS do banco.sql. Pode rodar de novo sem problema (não apaga nada).
-- ============================================================

-- O "relógio" do banco (roda a cada minuto) e o envio de pedidos para a função de avisos
create extension if not exists pg_cron;
create extension if not exists pg_net;

-- ---------- tarefas e compromissos ----------
create table if not exists public.agenda (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users on delete cascade,
  tipo        text not null default 'Tarefa' check (tipo in ('Tarefa', 'Compromisso')),
  titulo      text not null check (char_length(titulo) between 1 and 200),
  notas       text not null default '' check (char_length(notas) <= 2000),
  dia         date not null,
  hora        time,                         -- vazio = o dia todo
  fuso        text not null default 'America/Sao_Paulo',
  aviso       int check (aviso between -1440 and 43200),   -- minutos ANTES do horário (sem horário: antes da meia-noite do dia; -480 = no dia às 8h). Vazio = não avisar
  repete      text not null default '' check (repete in ('', 'dia', 'semana', 'mes', 'ano')),
  feito       boolean not null default false,
  feito_em    timestamptz,
  aviso_em    timestamptz,                  -- quando o próximo aviso sai (o banco calcula)
  aviso_dia   date,                         -- de que dia é o próximo aviso (muda nas que repetem)
  avisado_em  timestamptz,                  -- quando o último aviso saiu
  criado_em   timestamptz not null default now()
);
create index if not exists agenda_user_dia on public.agenda (user_id, dia);
create index if not exists agenda_aviso on public.agenda (aviso_em) where aviso_em is not null;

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

-- ---------- configuração do servidor (só o próprio servidor lê) ----------
create table if not exists public.agenda_config (
  id              int primary key default 1 check (id = 1),
  segredo         text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  url             text,            -- endereço da função agenda-avisos (a própria função preenche)
  vapid_publica   text,            -- chaves dos avisos (a própria função cria)
  vapid_privada   jsonb,
  ultimo_pedido   bigint,
  ultima_chamada  timestamptz
);
insert into public.agenda_config (id) values (1) on conflict (id) do nothing;

-- ---------- próximo aviso de um item ----------
create or replace function public.agenda_proximo(p_dia date, p_hora time, p_fuso text, p_aviso int, p_repete text, p_depois timestamptz,
                                                 out quando timestamptz, out ocorre date)
language plpgsql stable set search_path = public as $$
declare
  passo interval; k int := 0; d date; n int := 0;
begin
  quando := null; ocorre := null;
  if p_aviso is null then return; end if;
  passo := case p_repete when 'dia' then interval '1 day' when 'semana' then interval '7 days'
                         when 'mes' then interval '1 month' when 'ano' then interval '1 year' end;
  if passo is null then
    quando := ((p_dia + coalesce(p_hora, time '00:00')) - make_interval(mins => p_aviso)) at time zone p_fuso;
    ocorre := p_dia;
    if quando <= p_depois then quando := null; ocorre := null; end if;   -- o horário do aviso já passou
    return;
  end if;
  if p_repete in ('dia', 'semana') then    -- pula direto para perto de hoje
    k := greatest(0, floor(((p_depois at time zone p_fuso)::date - p_dia - 31 - abs(p_aviso) / 1440)::numeric
                           / (case p_repete when 'dia' then 1 else 7 end))::int);
  end if;
  loop
    d := (p_dia + k * passo)::date;        -- sempre a partir do 1º dia (31/jan → 28/fev → 31/mar)
    quando := ((d + coalesce(p_hora, time '00:00')) - make_interval(mins => p_aviso)) at time zone p_fuso;
    if quando > p_depois then ocorre := d; return; end if;
    k := k + 1; n := n + 1;
    if n > 5000 then quando := null; return; end if;
  end loop;
end $$;

-- ---------- ao salvar: confere o fuso e calcula o próximo aviso ----------
create or replace function public.agenda_antes_de_salvar() returns trigger
language plpgsql set search_path = public as $$
declare r record;
begin
  perform now() at time zone new.fuso;       -- erro se o fuso não existir
  new.titulo := btrim(new.titulo);
  if tg_op = 'INSERT' or (new.dia, new.hora, new.fuso, new.aviso, new.repete, new.feito)
                         is distinct from (old.dia, old.hora, old.fuso, old.aviso, old.repete, old.feito) then
    if new.feito then
      new.aviso_em := null; new.aviso_dia := null;
    else
      select * into r from public.agenda_proximo(new.dia, new.hora, new.fuso, new.aviso, new.repete, now());
      new.aviso_em := r.quando; new.aviso_dia := r.ocorre;
    end if;
    new.avisado_em := null;
  end if;
  if new.feito and new.feito_em is null then new.feito_em := now(); end if;
  if not new.feito then new.feito_em := null; end if;
  return new;
end $$;
drop trigger if exists agenda_antes_de_salvar on public.agenda;
create trigger agenda_antes_de_salvar before insert or update on public.agenda
  for each row execute function public.agenda_antes_de_salvar();

-- ---------- cada pessoa só vê e mexe nos próprios dados ----------
alter table public.agenda           enable row level security;
alter table public.avisos_aparelhos enable row level security;
alter table public.agenda_config    enable row level security;   -- sem regra: só o servidor lê
drop policy if exists dono on public.agenda;
drop policy if exists dono on public.avisos_aparelhos;
create policy dono on public.agenda           for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy dono on public.avisos_aparelhos for all to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

revoke all on public.agenda, public.avisos_aparelhos, public.agenda_config from anon, authenticated;
grant select, delete on public.agenda to authenticated;
grant insert (tipo, titulo, notas, dia, hora, fuso, aviso, repete, feito) on public.agenda to authenticated;   -- o horário do aviso, só o banco calcula
grant update (tipo, titulo, notas, dia, hora, fuso, aviso, repete, feito) on public.agenda to authenticated;
grant select, insert, update, delete on public.avisos_aparelhos to authenticated;
grant all on public.agenda, public.avisos_aparelhos, public.agenda_config to service_role;

-- ---------- o relógio: a cada minuto, se tem aviso na hora, chama a função agenda-avisos ----------
create or replace function public.agenda_chamar() returns void
language plpgsql security definer set search_path = public as $$
declare c public.agenda_config; pid bigint;
begin
  select * into c from public.agenda_config where id = 1;
  if c.url is null then return; end if;                                    -- a função ainda não foi ligada pelo app
  if not exists (select 1 from public.agenda where aviso_em <= now()) then return; end if;
  select net.http_post(url := c.url, body := '{"acao":"enviar"}'::jsonb,
                       headers := jsonb_build_object('Content-Type', 'application/json', 'x-segredo', c.segredo),
                       timeout_milliseconds := 25000) into pid;
  update public.agenda_config set ultimo_pedido = pid, ultima_chamada = now() where id = 1;
end $$;

-- ---------- para a função: o que avisar agora ----------
create or replace function public.agenda_para_enviar() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x order by x.aviso_em), '[]'::jsonb) from (
    select a.id, a.user_id, a.aviso_em,
           a.aviso_em < now() - interval '12 hours' as atrasado,
           (case a.tipo when 'Compromisso' then '📅 ' else '✅ ' end) || a.titulo as titulo,
           a.tipo || ' · ' ||
             (case a.aviso_dia - (now() at time zone a.fuso)::date
                when 0 then 'hoje' when 1 then 'amanhã' when -1 then 'ontem'
                else 'dia ' || to_char(a.aviso_dia, 'DD/MM') end) ||
             (case when a.hora is null then ' (o dia todo)' else ' às ' || to_char(a.hora, 'HH24:MI') end) ||
             (case when a.notas <> '' then E'\n' || left(a.notas, 160) else '' end) as corpo,
           (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'endpoint', s.endpoint, 'p256dh', s.p256dh, 'auth', s.auth)), '[]'::jsonb)
              from public.avisos_aparelhos s where s.user_id = a.user_id) as aparelhos
      from public.agenda a
     where a.aviso_em <= now() and not a.feito
     order by a.aviso_em
     limit 300) x
$$;

-- ---------- para a função: marcar como avisado (as que repetem pulam para a próxima vez) ----------
create or replace function public.agenda_marcar_avisados(p_ids uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  update public.agenda a set avisado_em = now(),
         aviso_em = case when b.repete = '' then null else p.quando end,
         aviso_dia = case when b.repete = '' then null else p.ocorre end
    from public.agenda b
    cross join lateral public.agenda_proximo(b.dia, b.hora, b.fuso, b.aviso, b.repete, greatest(now(), b.aviso_em)) p
   where a.id = b.id and a.id = any(p_ids);
  get diagnostics n = row_count;
  return n;
end $$;

-- ---------- para o app: o relógio está funcionando? ----------
create or replace function public.agenda_estado() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare c public.agenda_config; r record; tem_relogio boolean := false;
begin
  if auth.uid() is null then return null; end if;
  select * into c from public.agenda_config where id = 1;
  begin
    select exists (select 1 from cron.job where jobname = 'agenda-avisos') into tem_relogio;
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
    'proximo_aviso', (select min(aviso_em) from public.agenda where user_id = auth.uid()));
end $$;

revoke execute on function public.agenda_chamar(), public.agenda_para_enviar(), public.agenda_marcar_avisados(uuid[]) from public, anon, authenticated;
grant execute on function public.agenda_para_enviar(), public.agenda_marcar_avisados(uuid[]) to service_role;
revoke execute on function public.agenda_estado() from public, anon;
grant execute on function public.agenda_estado() to authenticated;

-- ---------- liga o relógio (e uma faxina diária do histórico dele) ----------
do $$
begin
  if exists (select 1 from cron.job where jobname = 'agenda-avisos') then perform cron.unschedule('agenda-avisos'); end if;
  perform cron.schedule('agenda-avisos', '* * * * *', 'select public.agenda_chamar()');
  if exists (select 1 from cron.job where jobname = 'agenda-faxina') then perform cron.unschedule('agenda-faxina'); end if;
  perform cron.schedule('agenda-faxina', '17 4 * * *', $f$delete from cron.job_run_details where end_time < now() - interval '3 days'$f$);
end $$;
