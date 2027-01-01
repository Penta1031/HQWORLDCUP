create table hq_live_config(id int primary key default 1 check(id=1), host_hash text not null);
create table hq_live_rooms(
 id text primary key, phase text not null default 'lobby', seed int[] not null default '{}', wins int[] not null default '{}',
 play jsonb, locked boolean not null default false, cap int not null default 70, rev int not null default 0,
 last_push timestamptz not null default 'epoch', push_chat bigint not null default 0, created_at timestamptz not null default now());
create table hq_live_members(
 id bigint generated always as identity primary key, room text not null references hq_live_rooms on delete cascade,
 token uuid not null unique default gen_random_uuid(), nick text not null, host boolean not null default false,
 kicked boolean not null default false, seen timestamptz not null default now(), last_chat timestamptz not null default 'epoch');
create unique index hq_live_members_nick on hq_live_members(room, lower(nick)) where not kicked;
create table hq_live_votes(room text not null references hq_live_rooms on delete cascade, match int not null,
 member bigint not null references hq_live_members on delete cascade, side int not null check(side in (0,1)), primary key(room,match,member));
create index hq_live_votes_member on hq_live_votes(member);
create table hq_live_chat(id bigint generated always as identity primary key, room text not null references hq_live_rooms on delete cascade,
 member bigint not null references hq_live_members on delete cascade, body text not null, deleted boolean not null default false, at timestamptz not null default now());
create index hq_live_chat_room on hq_live_chat(room,id);
create index hq_live_chat_member on hq_live_chat(member);
alter table hq_live_config enable row level security; alter table hq_live_rooms enable row level security;
alter table hq_live_members enable row level security; alter table hq_live_votes enable row level security; alter table hq_live_chat enable row level security;
revoke all on hq_live_config,hq_live_rooms,hq_live_members,hq_live_votes,hq_live_chat from anon,authenticated;

create policy hq_live_listen on realtime.messages for select to anon using (realtime.messages.extension='broadcast' and realtime.topic() like 'hqlive:%');

create function hq_live_state(r hq_live_rooms) returns jsonb language sql stable set search_path='' as $$
 select jsonb_build_object('rev',r.rev,'phase',r.phase,'seed',r.seed,'wins',r.wins,'play',r.play,'locked',r.locked,
  'now',(extract(epoch from clock_timestamp())*1000)::bigint,
  'votes',(select jsonb_build_array(count(*) filter(where side=0),count(*) filter(where side=1)) from public.hq_live_votes v
     where v.room=r.id and v.match=coalesce(array_length(r.wins,1),0) - case when r.phase in ('result','done') then 1 else 0 end),
  'online',(select count(*) from public.hq_live_members m where m.room=r.id and not m.kicked and m.seen>now()-interval '35 seconds'),
  'del',(select coalesce(jsonb_agg(c.id),'[]') from public.hq_live_chat c where c.room=r.id and c.deleted),
  'out',(select coalesce(jsonb_agg(m.id),'[]') from public.hq_live_members m where m.room=r.id and m.kicked)) $$;

create function hq_live_msgs(rid text, after bigint, lim int) returns jsonb language sql stable set search_path='' as $$
 select coalesce(jsonb_agg(jsonb_build_array(q.id,q.member,q.nick,q.host,q.body) order by q.id),'[]') from
 (select c.id,c.member,m.nick,m.host,c.body from public.hq_live_chat c join public.hq_live_members m on m.id=c.member
  where c.room=rid and c.id>after and not c.deleted order by c.id desc limit lim) q $$;

-- 0.9초에 한 번만 모아서 보낸다. 보냈으면 true. 호출 전에 방 행을 잠가 둔다.
create function hq_live_push(rid text, force boolean) returns boolean language plpgsql set search_path='' as $$
declare r public.hq_live_rooms; old bigint;
begin
 select * into r from public.hq_live_rooms where id=rid for update;
 if not force and r.last_push>clock_timestamp()-interval '900 milliseconds' then return false; end if;
 old:=r.push_chat;
 update public.hq_live_rooms set last_push=clock_timestamp(),
  push_chat=greatest(push_chat,coalesce((select max(id) from public.hq_live_chat where room=rid),0)) where id=rid;
 perform realtime.send(jsonb_build_object('s',public.hq_live_state(r),'c',public.hq_live_msgs(rid,old,60)),'t','hqlive:'||rid,true);
 return true;
end $$;

create function hq_live_me(rid text, tok uuid) returns hq_live_members language plpgsql set search_path='' as $$
declare m public.hq_live_members;
begin
 select * into m from public.hq_live_members where room=rid and token=tok;
 if m.id is null then raise exception 'NO_MEMBER'; end if;
 if m.kicked then raise exception 'KICKED'; end if;
 return m;
end $$;

create function hq_live_is_host(code text) returns boolean language sql stable set search_path='' as $$
 select exists(select 1 from public.hq_live_config where host_hash=encode(sha256(convert_to(coalesce(code,''),'UTF8')),'hex')) $$;

create function hq_live_create(code text) returns text language plpgsql security definer set search_path='' as $$
declare rid text:=substr(replace(gen_random_uuid()::text,'-',''),1,16);
begin
 if not public.hq_live_is_host(code) then raise exception 'NOT_HOST'; end if;
 delete from public.hq_live_rooms where created_at<now()-interval '24 hours';
 insert into public.hq_live_rooms(id) values(rid); return rid;
end $$;

create function hq_live_current(code text) returns jsonb language plpgsql security definer set search_path='' as $$
begin
 if not public.hq_live_is_host(code) then raise exception 'NOT_HOST'; end if;
 return (select jsonb_build_object('id',id,'phase',phase,'at',created_at) from public.hq_live_rooms
  where created_at>now()-interval '24 hours' order by created_at desc limit 1);
end $$;

create function hq_live_join(rid text, name text, code text default null) returns jsonb language plpgsql security definer set search_path='' as $$
declare r public.hq_live_rooms; h boolean; m public.hq_live_members; n text:=btrim(regexp_replace(coalesce(name,''),'[[:space:][:cntrl:]]+',' ','g'));
begin
 select * into r from public.hq_live_rooms where id=rid and created_at>now()-interval '24 hours' for update;
 if r.id is null then raise exception 'NO_ROOM'; end if;
 h:=code is not null and public.hq_live_is_host(code);
 if char_length(n)<1 or char_length(n)>12 then raise exception 'BAD_NICK'; end if;
 if not h then
  if r.locked then raise exception 'LOCKED'; end if;
  if n ~ '방장' then raise exception 'BAD_NICK'; end if;
  if (select count(*) from public.hq_live_members where room=rid and not kicked and seen>now()-interval '35 seconds')>=r.cap then raise exception 'FULL'; end if;
  if (select count(*) from public.hq_live_members where room=rid)>=600 then raise exception 'FULL'; end if;
 end if;
 -- 2분 넘게 안 보인 사람의 닉네임은 다시 쓸 수 있게 비운다
 update public.hq_live_members set nick=left(nick,12)||' #'||id where room=rid and lower(nick)=lower(n) and not kicked and seen<now()-interval '2 minutes';
 begin
  insert into public.hq_live_members(room,nick,host) values(rid,n,h) returning * into m;
 exception when unique_violation then raise exception 'NICK_TAKEN'; end;
 return jsonb_build_object('token',m.token,'id',m.id,'nick',m.nick,'host',m.host);
end $$;

create function hq_live_sync(rid text, tok uuid, after bigint) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.hq_live_members; r public.hq_live_rooms;
begin
 m:=public.hq_live_me(rid,tok);
 update public.hq_live_members set seen=now() where id=m.id;
 select * into r from public.hq_live_rooms where id=rid;
 return jsonb_build_object('s',public.hq_live_state(r),'c',public.hq_live_msgs(rid,after,80),
  'my',(select side from public.hq_live_votes where room=rid and member=m.id and match=coalesce(array_length(r.wins,1),0) - case when r.phase in ('result','done') then 1 else 0 end));
end $$;

create function hq_live_flush(rid text, tok uuid) returns boolean language plpgsql security definer set search_path='' as $$
begin perform public.hq_live_me(rid,tok); return public.hq_live_push(rid,false); end $$;

create function hq_live_say(rid text, tok uuid, msg text) returns boolean language plpgsql security definer set search_path='' as $$
declare m public.hq_live_members; b text:=btrim(regexp_replace(coalesce(msg,''),'[[:space:][:cntrl:]]+',' ','g'));
begin
 m:=public.hq_live_me(rid,tok);
 perform 1 from public.hq_live_rooms where id=rid for update;
 if b='' or char_length(b)>200 then raise exception 'BAD_TEXT'; end if;
 update public.hq_live_members set last_chat=clock_timestamp(),seen=now() where id=m.id and last_chat<clock_timestamp()-interval '1 second';
 if not found then raise exception 'TOO_FAST'; end if;
 insert into public.hq_live_chat(room,member,body) values(rid,m.id,b);
 return public.hq_live_push(rid,false);
end $$;

create function hq_live_vote(rid text, tok uuid, mt int, sd int) returns boolean language plpgsql security definer set search_path='' as $$
declare m public.hq_live_members; r public.hq_live_rooms;
begin
 m:=public.hq_live_me(rid,tok);
 select * into r from public.hq_live_rooms where id=rid for update;
 if r.phase<>'match' or mt<>coalesce(array_length(r.wins,1),0) then raise exception 'CLOSED'; end if;
 insert into public.hq_live_votes values(rid,mt,m.id,sd) on conflict(room,match,member) do update set side=excluded.side;
 return public.hq_live_push(rid,false);
end $$;

create function hq_live_host(rid text, tok uuid, act text, arg jsonb default '{}') returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.hq_live_members; r public.hq_live_rooms; w int; sz int; nodes int[]; a int; b int; va int; vb int; s int[]; t bigint;
begin
 m:=public.hq_live_me(rid,tok);
 if not m.host then raise exception 'NOT_HOST'; end if;
 select * into r from public.hq_live_rooms where id=rid for update;
 w:=coalesce(array_length(r.wins,1),0); sz:=coalesce(array_length(r.seed,1),0);
 t:=(extract(epoch from clock_timestamp())*1000)::bigint;
 if act='start' then
  select array_agg(x::int order by o) into s from jsonb_array_elements_text(arg->'seed') with ordinality e(x,o);
  if coalesce(array_length(s,1),0) not in (16,32,64) or (select count(distinct x) from unnest(s) x)<>array_length(s,1) then raise exception 'BAD_SEED'; end if;
  delete from public.hq_live_votes where room=rid;
  update public.hq_live_rooms set phase='match',seed=s,wins='{}',play=jsonb_build_object('q',jsonb_build_array(0,1),'at',t+4000) where id=rid;
 elsif act='play' and r.phase<>'lobby' then
  update public.hq_live_rooms set play=case when arg ? 'q' then jsonb_build_object('q',arg->'q','at',t+1500) else null end where id=rid;
 elsif act='close' and r.phase='match' then
  if (arg->>'m')::int is distinct from w then raise exception 'CLOSED'; end if;
  nodes:=r.seed||r.wins; a:=nodes[2*w+1]; b:=nodes[2*w+2];
  select count(*) filter(where side=0),count(*) filter(where side=1) into va,vb from public.hq_live_votes where room=rid and match=w;
  if va=vb and arg->>'pick' is null then return jsonb_build_object('tie',true); end if;
  a:=case when va>vb then a when vb>va then b when (arg->>'pick')::int=0 then a else b end;
  update public.hq_live_rooms set wins=r.wins||a,phase=case when w+1=sz-1 then 'done' else 'result' end,
   play=case when w+1=sz-1 then jsonb_build_object('q',jsonb_build_array(case when a=nodes[2*w+1] then 0 else 1 end),'at',t+5000) end where id=rid;
 elsif act='next' and r.phase='result' then
  update public.hq_live_rooms set phase='match',play=jsonb_build_object('q',jsonb_build_array(0,1),'at',t+3000) where id=rid;
 elsif act='undo' and w>0 then
  if r.phase='match' then delete from public.hq_live_votes where room=rid and match=w; end if;
  update public.hq_live_rooms set phase='match',wins=r.wins[1:w-1],play=null where id=rid;
 elsif act='lobby' then
  delete from public.hq_live_votes where room=rid;
  update public.hq_live_rooms set phase='lobby',seed='{}',wins='{}',play=null where id=rid;
 elsif act='lock' then update public.hq_live_rooms set locked=(arg->>'on')::boolean where id=rid;
 elsif act='del' then update public.hq_live_chat set deleted=true where room=rid and id=(arg->>'id')::bigint;
 elsif act='kick' then
  update public.hq_live_members set kicked=true where room=rid and id=(arg->>'id')::bigint and not host;
  update public.hq_live_chat c set deleted=true where c.room=rid and c.member=(arg->>'id')::bigint and exists(select 1 from public.hq_live_members x where x.id=c.member and x.kicked);
  delete from public.hq_live_votes v where v.room=rid and v.member=(arg->>'id')::bigint and v.match=w and exists(select 1 from public.hq_live_members x where x.id=v.member and x.kicked);
 elsif act='end' then delete from public.hq_live_rooms where id=rid;
  perform realtime.send('{"end":true}'::jsonb,'t','hqlive:'||rid,true); return '{"ok":true}';
 else raise exception 'BAD_ACT'; end if;
 update public.hq_live_rooms set rev=rev+1 where id=rid;
 perform public.hq_live_push(rid,true);
 return '{"ok":true}';
end $$;

revoke execute on function hq_live_state(hq_live_rooms),hq_live_msgs(text,bigint,int),hq_live_push(text,boolean),hq_live_me(text,uuid),hq_live_is_host(text) from public,anon,authenticated;
revoke execute on function hq_live_create(text),hq_live_current(text),hq_live_join(text,text,text),hq_live_sync(text,uuid,bigint),hq_live_flush(text,uuid),hq_live_say(text,uuid,text),hq_live_vote(text,uuid,int,int),hq_live_host(text,uuid,text,jsonb) from public;
grant execute on function hq_live_create(text),hq_live_current(text),hq_live_join(text,text,text),hq_live_sync(text,uuid,bigint),hq_live_flush(text,uuid),hq_live_say(text,uuid,text),hq_live_vote(text,uuid,int,int),hq_live_host(text,uuid,text,jsonb) to anon;
