-- =====================================================================
-- Pole2 깃발 원정대 · 순위판용 Supabase 설정
-- Supabase 대시보드 > SQL Editor > New query 에 이 파일 전체를 붙여 넣고 Run 을 눌러요.
-- 여러 번 실행해도 괜찮아요. (운영진 비밀번호만 새로 바뀌어요)
--
-- ★ 아래 '★ 운영진 비밀번호' 줄의 '0000' 을 원하는 비밀번호로 바꾼 뒤 실행하세요. (6자리 이상 추천)
-- =====================================================================
create extension if not exists pgcrypto with schema extensions;

-- ---------- 표 ----------
create table if not exists public.fg_game (
  id         int primary key default 1 check (id = 1),
  round      int not null default 1,
  status     text not null default 'waiting' check (status in ('waiting','playing')),
  started_at timestamptz
);
insert into public.fg_game (id) values (1) on conflict (id) do nothing;
-- 게임 방식: free(자유 모드, 언제든) / race(순위 대회, 운영진이 일괄 시작)
alter table public.fg_game add column if not exists mode text not null default 'free';
alter table public.fg_game drop constraint if exists fg_game_mode_check;
alter table public.fg_game add constraint fg_game_mode_check check (mode in ('free','race'));

create table if not exists public.fg_admin (
  id       int primary key default 1 check (id = 1),
  pin_hash text not null
);
insert into public.fg_admin (id, pin_hash)
values (1, extensions.crypt('0000', extensions.gen_salt('bf')))   -- ★ 운영진 비밀번호
on conflict (id) do update set pin_hash = excluded.pin_hash;

create table if not exists public.fg_players (
  id            bigint generated always as identity primary key,
  round         int not null,
  token         uuid not null,
  name          text not null check (char_length(name) between 1 and 20),
  solved        int not null default 0 check (solved between 0 and 12),
  last_solve_at timestamptz,
  finished_at   timestamptz,
  created_at    timestamptz not null default now(),
  unique (round, token)
);

-- 표는 모두 잠가요. 화면은 아래 함수로만 읽고 써요.
alter table public.fg_game    enable row level security;
alter table public.fg_admin   enable row level security;
alter table public.fg_players enable row level security;
revoke all on public.fg_game, public.fg_admin, public.fg_players from anon, authenticated;

-- ---------- 참가자용 함수 ----------
create or replace function public.fg_state()
returns json language sql stable security definer set search_path = public as $$
  select json_build_object(
    'mode', g.mode, 'round', g.round, 'status', g.status, 'started_at', g.started_at, 'now', now(),
    'players', (select count(*) from fg_players p where p.round = g.round))
  from fg_game g where g.id = 1;
$$;

create or replace function public.fg_join(p_token uuid, p_name text)
returns json language plpgsql security definer set search_path = public as $$
declare
  g fg_game;
  n text := left(btrim(coalesce(p_name, '')), 20);
begin
  if n = '' then raise exception '이름을 입력해 주세요'; end if;
  select * into g from fg_game where id = 1;
  insert into fg_players (round, token, name) values (g.round, p_token, n)
  on conflict (round, token) do update set name = excluded.name;
  return fg_state();
end $$;

create or replace function public.fg_solve(p_token uuid, p_solved int)
returns void language plpgsql security definer set search_path = public as $$
declare v int := least(greatest(coalesce(p_solved, 0), 0), 12);
begin
  update fg_players p
     set solved = v, last_solve_at = now()
    from fg_game g
   where g.id = 1 and g.status = 'playing'
     and p.round = g.round and p.token = p_token
     and p.finished_at is null and v > p.solved;
end $$;

create or replace function public.fg_finish(p_token uuid)
returns json language plpgsql security definer set search_path = public as $$
declare
  g fg_game;
  r fg_players;
  rk int;
begin
  select * into g from fg_game where id = 1;
  if g.status <> 'playing' then return json_build_object('ok', false); end if;
  update fg_players set finished_at = coalesce(finished_at, now())
   where round = g.round and token = p_token
  returning * into r;
  if r.id is null then return json_build_object('ok', false); end if;
  select count(*) + 1 into rk from fg_players
   where round = g.round and finished_at is not null and finished_at < r.finished_at;
  return json_build_object('ok', true, 'rank', rk,
    'seconds', extract(epoch from r.finished_at - g.started_at));
end $$;

-- ---------- 운영진용 함수 ----------
create or replace function public.fg_admin_ok(p_pin text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from fg_admin
                  where id = 1 and pin_hash = extensions.crypt(coalesce(p_pin, ''), pin_hash));
$$;

create or replace function public.fg_admin_start(p_pin text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if not fg_admin_ok(p_pin) then raise exception '비밀번호가 맞지 않아요'; end if;
  update fg_game set status = 'playing', started_at = now() where id = 1 and status = 'waiting';
  return fg_state();
end $$;

create or replace function public.fg_admin_reset(p_pin text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if not fg_admin_ok(p_pin) then raise exception '비밀번호가 맞지 않아요'; end if;
  update fg_game set round = round + 1, status = 'waiting', started_at = null where id = 1;
  return fg_state();
end $$;

create or replace function public.fg_admin_mode(p_pin text, p_mode text)
returns json language plpgsql security definer set search_path = public as $$
begin
  if not fg_admin_ok(p_pin) then raise exception '비밀번호가 맞지 않아요'; end if;
  if p_mode not in ('free','race') then raise exception '알 수 없는 방식이에요'; end if;
  update fg_game
     set round = case when p_mode = 'race' and mode <> 'race' then round + 1 else round end,
         mode = p_mode, status = 'waiting', started_at = null
   where id = 1;
  return fg_state();
end $$;

create or replace function public.fg_admin_board(p_pin text)
returns json language plpgsql stable security definer set search_path = public as $$
declare list json;
begin
  if not fg_admin_ok(p_pin) then raise exception '비밀번호가 맞지 않아요'; end if;
  select coalesce(json_agg(json_build_object(
           'name', p.name, 'solved', p.solved,
           'last_solve_at', p.last_solve_at, 'finished_at', p.finished_at,
           'seconds', case when p.finished_at is not null
                           then extract(epoch from p.finished_at - g.started_at) end)
         order by (p.finished_at is null), p.finished_at, p.solved desc,
                  p.last_solve_at nulls last, p.created_at), '[]'::json)
    into list
    from fg_players p join fg_game g on g.id = 1 and p.round = g.round;
  return json_build_object('state', fg_state(), 'players', list);
end $$;

-- 화면(anon)에서는 아래 함수만 부를 수 있어요.
revoke execute on function public.fg_state(), public.fg_join(uuid, text), public.fg_solve(uuid, int),
  public.fg_finish(uuid), public.fg_admin_ok(text), public.fg_admin_start(text),
  public.fg_admin_reset(text), public.fg_admin_mode(text, text), public.fg_admin_board(text) from public;
grant execute on function public.fg_state(), public.fg_join(uuid, text), public.fg_solve(uuid, int),
  public.fg_finish(uuid), public.fg_admin_ok(text), public.fg_admin_start(text),
  public.fg_admin_reset(text), public.fg_admin_mode(text, text), public.fg_admin_board(text) to anon, authenticated;

notify pgrst, 'reload schema';
