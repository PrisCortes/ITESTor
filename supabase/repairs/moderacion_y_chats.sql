-- Reparación para el SQL Editor de Supabase. Requiere el módulo social y administrativo de noviembre.
-- Instala la base de moderación si falta; después aplica las dos revisiones de diciembre.
begin;
do $repair$
begin
  if to_regclass('public.account_retirements') is null then
    execute $foundation$
drop trigger if exists user_blocks_create_report on public.user_blocks;
-- El disparador anterior copiaba el motivo y la marca de tiempo del bloqueo.
delete from public.user_reports r using public.user_blocks b
where r.status='OPEN' and r.reporter_id=b.blocker_id and r.reported_user_id=b.blocked_id
  and r.reason=b.reason and r.created_at=b.created_at;

alter table public.chats add column if not exists admin_sender_id uuid references public.profiles(id);
create unique index if not exists moderation_chat_pair on public.chats(participant_a,participant_b) where admin_sender_id is not null;

create table if not exists public.account_retirements (
  user_id uuid primary key references public.profiles(id), requested_by uuid not null references public.profiles(id),
  reason text not null, requested_at timestamptz not null default now(), finished_at timestamptz
);
alter table public.account_retirements enable row level security;
revoke all on public.account_retirements from public,anon,authenticated;

-- Separar la identidad de acceso del perfil histórico solo al finalizar la baja.
alter table public.profiles add column if not exists retired_at timestamptz;
alter table public.profiles add column if not exists login_id uuid generated always as
  (case when retired_at is null then id end) stored references auth.users(id) on delete cascade;
alter table public.profiles drop constraint if exists profiles_id_fkey;
create unique index if not exists profiles_login_identity on public.profiles(login_id);
create or replace function public.protect_retirement_date() returns trigger language plpgsql as $$
begin
  if current_user in ('authenticated','anon') and new.retired_at is distinct from old.retired_at then
    raise exception 'Cambio de cuenta no permitido';
  end if;
  return new;
end $$;
create trigger profiles_protect_retirement before update on public.profiles for each row execute function public.protect_retirement_date();

create or replace function public.moderation_message(recipient uuid, body text) returns uuid
language plpgsql security definer set search_path=public as $$
declare thread uuid; sent uuid;
begin
  if not public.is_admin() or recipient=auth.uid() then raise exception 'Destinatario no válido'; end if;
  insert into public.chats(participant_a,participant_b,admin_sender_id) values(auth.uid(),recipient,auth.uid())
  on conflict (participant_a,participant_b) where admin_sender_id is not null do update set updated_at=now()
  returning id into thread;
  delete from public.chat_hidden_users where chat_id=thread and user_id=recipient;
  insert into public.messages(chat_id,sender_id,content) values(thread,auth.uid(),body) returning id into sent;
  return sent;
end $$;
revoke all on function public.moderation_message(uuid,text) from public,anon,authenticated;

create or replace function public.guard_market_insert() returns trigger language plpgsql security definer set search_path=public as $$
declare parties uuid[]; actor uuid; sender uuid;
begin
  case tg_table_name
  when 'messages' then
    select admin_sender_id into sender from public.chats where id=new.chat_id;
    if sender is not null and (new.sender_id<>sender or not public.is_admin()) then raise exception 'Conversación de solo lectura'; end if;
    return new;
  when 'chats' then
    if new.admin_sender_id is not null then
      if not public.is_admin() or new.admin_sender_id<>auth.uid() or new.participant_a<>auth.uid()
        or new.transaction_request_id is not null or new.loan_request_id is not null then raise exception 'Conversación administrativa inválida'; end if;
      return new;
    end if;
    parties:=array[new.participant_a,new.participant_b];
  when 'publications' then parties:=array[new.owner_id];
  when 'favorites' then parties:=array[new.user_id];
  when 'loan_requests' then parties:=array[new.requester_id];
  when 'loan_offers' then parties:=array[new.lender_id,(select requester_id from public.loan_requests where id=new.loan_request_id)];
  when 'transaction_requests' then parties:=array[new.buyer_id,new.seller_id];
  when 'transactions' then parties:=array[new.buyer_id,new.seller_id];
  when 'loans' then parties:=array[new.requester_id,new.lender_id];
  end case;
  for actor in select distinct x from unnest(parties) x order by x loop
    perform 1 from public.profiles where id=actor for share;
    if exists(select 1 from public.user_roles where user_id=actor and role='ADMIN')
       or exists(select 1 from public.account_retirements where user_id=actor) then
      raise exception 'Esta cuenta no puede iniciar operaciones en el mercado';
    end if;
  end loop;
  return new;
end $$;
do $$ declare rel text; begin
  foreach rel in array array['chats','messages','publications','favorites','transaction_requests','transactions','loan_requests','loan_offers','loans'] loop
    execute format('create trigger market_insert_guard before insert on public.%I for each row execute function public.guard_market_insert()',rel);
  end loop;
end $$;

create or replace function public.assert_unblocked_interaction()
returns trigger language plpgsql security definer set search_path = public as $$
declare other_user uuid;
begin
  if tg_table_name = 'transaction_requests' then
    if public.users_blocked_between(new.buyer_id, new.seller_id) then raise exception 'No puedes iniciar una interacción con este usuario'; end if;
  elsif tg_table_name = 'chats' then
    if new.admin_sender_id is not null and public.is_admin() then return new; end if;
    if public.users_blocked_between(new.participant_a, new.participant_b) then raise exception 'No puedes iniciar una interacción con este usuario'; end if;
  elsif tg_table_name = 'messages' then
    if public.is_admin() and exists(select 1 from public.chats where id=new.chat_id and admin_sender_id=auth.uid()) then return new; end if;
    select case when c.participant_a = new.sender_id then c.participant_b else c.participant_a end into other_user from public.chats c where c.id = new.chat_id;
    if other_user is null or public.users_blocked_between(new.sender_id, other_user) then raise exception 'No puedes enviar mensajes a este usuario'; end if;
  elsif tg_table_name = 'loan_offers' then
    select requester_id into other_user from public.loan_requests where id = new.loan_request_id;
    if other_user is null or public.users_blocked_between(new.lender_id, other_user) then raise exception 'No puedes iniciar una interacción con este usuario'; end if;
  end if;
  return new;
end;
$$;

create or replace function public.protect_chat_participants() returns trigger language plpgsql as $$
begin
  if (new.admin_sender_id,new.participant_a,new.participant_b,new.transaction_request_id,new.loan_request_id)
    is distinct from (old.admin_sender_id,old.participant_a,old.participant_b,old.transaction_request_id,old.loan_request_id)
    then raise exception 'Los participantes y el origen de un chat son permanentes'; end if;
  return new;
end $$;
create trigger protect_chat_origin before update on public.chats for each row execute function public.protect_chat_participants();

grant execute on function public.is_active_user() to authenticated;

-- Una cancelación o modificación posterior no vuelve a publicar un artículo retirado.
create or replace function public.keep_listing_removed() returns trigger language plpgsql as $$
begin
  if old.removed_at is not null then
    new.removed_at:=old.removed_at; new.removal_reason:=old.removal_reason; new.removed_by:=old.removed_by;
    new.status:='COMPLETED'; new.completed_at:=coalesce(old.completed_at,now());
  end if;
  return new;
end $$;
create trigger keep_publication_removed before update on public.publications for each row execute function public.keep_listing_removed();

create or replace function public.finish_account_retirement(target uuid) returns void
language plpgsql security definer set search_path=public as $$
begin
  perform 1 from public.account_retirements where user_id=target and finished_at is null for update;
  if not found then return; end if;
  if exists(select 1 from public.transactions where target in(buyer_id,seller_id) and status not in ('CANCELLED','COMPLETED'))
     or exists(select 1 from public.loans where target in(requester_id,lender_id) and status not in ('CANCELLED','CLOSED')) then return; end if;
  update public.account_retirements set finished_at=now() where user_id=target;
  update public.profiles set retired_at=now(), name='Cuenta dada de baja', email=target::text||'@itesa.edu.mx',
    avatar_path=null,avatar_url=null,career_id=null where id=target;
  insert into public.user_suspensions(user_id,admin_id,reason,kind)
    select user_id,requested_by,reason,'PERMANENT' from public.account_retirements where user_id=target;
  delete from public.push_subscriptions where user_id=target;
  -- Las fotos históricas quedan sin propietario. Se liberan ambas variantes de
  -- la columna de Storage antes de borrar la identidad en instalaciones antiguas.
  declare rel text; col text;
  begin
    foreach rel in array array['objects','buckets'] loop
      for col in select column_name from information_schema.columns
          where table_schema='storage' and table_name=rel and column_name in ('owner','owner_id') loop
        execute format('update storage.%I set %I=null where %I::text=$1',rel,col,col) using target::text;
      end loop;
    end loop;
  end;
  delete from auth.users where id=target;
end $$;
revoke all on function public.finish_account_retirement(uuid) from public,anon,authenticated;

create or replace function public.on_market_operation_finished() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if tg_table_name='transactions' then
    perform public.finish_account_retirement(new.buyer_id); perform public.finish_account_retirement(new.seller_id);
  else
    perform public.finish_account_retirement(new.requester_id); perform public.finish_account_retirement(new.lender_id);
  end if;
  return null;
end $$;
create constraint trigger transaction_retire_account after update on public.transactions deferrable initially deferred
  for each row when (new.status in ('COMPLETED','CANCELLED') and old.status<>new.status) execute function public.on_market_operation_finished();
create constraint trigger loan_retire_account after update on public.loans deferrable initially deferred
  for each row when (new.status in ('CLOSED','CANCELLED') and old.status<>new.status) execute function public.on_market_operation_finished();

create or replace function public.admin_moderate(p_action text,p_target uuid,p_reason text default null)
returns uuid language plpgsql security definer set search_path=public as $$
declare sent uuid; subject uuid; listing uuid; label text; v_reason text:=trim(coalesce(p_reason,'')); report public.user_reports;
begin
  if not public.is_admin() then raise exception 'Se requiere una cuenta administradora'; end if;
  if p_action not in ('dismiss_publication','dismiss_user') and length(v_reason) not between 2 and 1000 then raise exception 'Indica un motivo de 2 a 1000 caracteres'; end if;
  case p_action
  when 'dismiss_publication' then perform public.admin_resolve_report('PUBLICATION',p_target,'DISMISSED',null); return null;
  when 'dismiss_user' then perform public.admin_resolve_report('USER',p_target,'DISMISSED',null); return null;
  when 'remove_reported_publication' then
    select publication_id into strict listing from public.publication_reports where id=p_target and status='OPEN' for update;
  when 'remove_publication' then listing:=p_target;
  when 'remove_loan' then
    update public.loan_requests set status='CANCELLED' where id=p_target and status='OPEN' returning requester_id,title into strict subject,label;
    update public.loan_offers set status='CANCELLED' where loan_request_id=p_target and status='PENDING';
    sent:=public.moderation_message(subject,'Solicitud de préstamo retirada · '||label||E'\n'||v_reason);
  when 'warn_user','delete_user' then
    select * into strict report from public.user_reports where id=p_target and status='OPEN' for update;
    subject:=report.reported_user_id;
    perform 1 from public.profiles where id=subject and retired_at is null for update;
    if not found or exists(select 1 from public.user_roles where user_id=subject) then raise exception 'Cuenta no disponible para esta acción'; end if;
    perform public.admin_resolve_report('USER',p_target,'RESOLVED',v_reason);
    if p_action='warn_user' then sent:=public.moderation_message(subject,'Advertencia de administración'||E'\n'||v_reason);
    else
      insert into public.account_retirements(user_id,requested_by,reason) values(subject,auth.uid(),v_reason);
      sent:=public.moderation_message(subject,'Baja de cuenta. Si tienes operaciones activas, tu acceso continuará hasta su cierre.'||E'\n'||v_reason);
      update public.publications set removed_at=now(),removed_by=auth.uid(),removal_reason=v_reason,status='COMPLETED',completed_at=coalesce(completed_at,now()) where owner_id=subject and removed_at is null;
      update public.publication_reports set status='RESOLVED',resolved_at=now(),resolved_by=auth.uid(),resolution=v_reason where status='OPEN' and publication_id in(select id from public.publications where owner_id=subject);
      update public.transaction_requests set status='REJECTED' where subject in(buyer_id,seller_id) and status='PENDING';
      update public.loan_requests set status='CANCELLED' where requester_id=subject and status='OPEN';
      update public.loan_offers o set status='CANCELLED' where o.status='PENDING' and (lender_id=subject or exists(select 1 from public.loan_requests r where r.id=o.loan_request_id and r.requester_id=subject));
      update public.user_reports set status='RESOLVED',resolved_by=auth.uid(),resolved_at=now(),resolution=v_reason where reported_user_id=subject and status='OPEN';
      perform public.finish_account_retirement(subject);
    end if;
  else raise exception 'Acción desconocida';
  end case;
  if listing is not null then
    update public.publications set removed_at=now(),removed_by=auth.uid(),removal_reason=v_reason,status='COMPLETED',completed_at=coalesce(completed_at,now())
      where id=listing and removed_at is null returning owner_id,title into strict subject,label;
    update public.transaction_requests set status='REJECTED' where publication_id=listing and status='PENDING';
    update public.publication_reports set status='RESOLVED',resolved_at=now(),resolved_by=auth.uid(),resolution=v_reason where publication_id=listing and status='OPEN';
    sent:=public.moderation_message(subject,'Publicación retirada · '||label||E'\n'||v_reason);
  end if;
  insert into public.admin_actions(admin_id,action_type,target_type,target_id,reason) values(auth.uid(),upper(p_action),'MODERATION',p_target,nullif(v_reason,''));
  return sent;
exception when no_data_found then
  raise exception 'El elemento ya fue atendido o dejó de estar disponible';
end $$;
revoke all on function public.admin_moderate(text,uuid,text) from public,anon;
grant execute on function public.admin_moderate(text,uuid,text) to authenticated;
create or replace function public.admin_remove_publication(p_publication_id uuid,p_reason text) returns void
language plpgsql security invoker set search_path=public as $$ begin perform public.admin_moderate('remove_publication',p_publication_id,p_reason); end $$;

create or replace function public.search_public_profiles(p_query text)
returns table(id uuid,name text,email text,career_id uuid,rating_average numeric,avatar_url text)
language sql stable security definer set search_path=public as $$
 select p.id,p.name,p.email,p.career_id,p.rating_average,p.avatar_url from public.profiles p
 where auth.uid() is not null and p.id<>auth.uid() and p.retired_at is null and lower(p.email)<>'administracion@itesa.edu.mx'
 and not exists(select 1 from public.user_roles r where r.user_id=p.id and r.role='ADMIN')
 and not public.users_blocked_between(auth.uid(),p.id)
 and (p.name ilike '%'||trim(p_query)||'%' or p.email ilike '%'||trim(p_query)||'%') order by p.name limit 20
$$;
-- La cuenta moderadora puede consultar el catálogo incluso tras un bloqueo.
create or replace function public.market_owner_visible(owner_id uuid) returns boolean
language sql stable security definer set search_path=public as $$
  select auth.uid() is null or public.is_admin() or not public.users_blocked_between(auth.uid(),owner_id)
$$;
revoke all on function public.market_owner_visible(uuid) from public;
grant execute on function public.market_owner_visible(uuid) to authenticated,anon;
alter policy "blocked users cannot see publications" on public.publications using (public.market_owner_visible(owner_id));
alter policy "blocked users cannot see loan requests" on public.loan_requests using (public.market_owner_visible(requester_id));

create or replace function public.admin_publication_reports()
returns table(id uuid,reason text,created_at timestamptz,title text,image_url text)
language sql stable security definer set search_path=public as $$
  select r.id,r.reason,r.created_at,p.title,
    (select i.public_url from public.publication_images i where i.publication_id=p.id order by i.position limit 1)
  from public.publication_reports r join public.publications p on p.id=r.publication_id
  where public.is_admin() and r.status='OPEN' order by r.created_at desc
$$;
revoke all on function public.admin_publication_reports() from public,anon;
grant execute on function public.admin_publication_reports() to authenticated;
revoke execute on function public.admin_suspend_user(uuid,text,text,timestamptz) from authenticated;
create or replace function public.admin_statistics()
returns jsonb language sql stable security definer set search_path = public as $$
  select case when public.is_admin() then jsonb_build_object(
    'total_users',(select count(*) from public.profiles where retired_at is null),
    'sales_completed_by_month',(select coalesce(jsonb_agg(x order by x->>'month'),'[]'::jsonb) from (select jsonb_build_object('month',to_char(coalesce(t.completed_at,t.updated_at),'YYYY-MM'),'count',count(*)) x from public.transactions t where t.status='COMPLETED' group by to_char(coalesce(t.completed_at,t.updated_at),'YYYY-MM')) q),
    'loans_completed',(select count(*) from public.loans where status='CLOSED'),
    'loans_overdue',(select count(*) from public.loans where status in ('ACTIVE','RETURN_PENDING') and expected_return_at < now() and lender_received_at is null),
    'total_publications',(select count(*) from public.publications where removed_at is null),
    'expired_requests_without_offer',(select count(*) from public.loan_requests r where r.status='EXPIRED' and not exists(select 1 from public.loan_offers o where o.loan_request_id=r.id))
  ) else null end;
$$;

create policy "retired profiles stay archived" on public.profiles as restrictive for update to authenticated
 using (retired_at is null) with check (retired_at is null);
$foundation$;
  end if;
end $repair$;

grant execute on function public.is_active_user(), public.is_admin() to authenticated;

create or replace function public.admin_publication_reports()
returns table(id uuid,reason text,created_at timestamptz,title text,image_url text)
language sql stable security definer set search_path=public as $$
  select r.id,r.reason,r.created_at,p.title,
    (select i.public_url from public.publication_images i where i.publication_id=p.id order by i.position limit 1)
  from public.publication_reports r join public.publications p on p.id=r.publication_id
  where public.is_admin() and r.status='OPEN' order by r.created_at desc
$$;
revoke all on function public.admin_publication_reports() from public,anon;
grant execute on function public.admin_publication_reports() to authenticated;

create or replace function public.admin_moderate(p_action text,p_target uuid,p_reason text default null)
returns uuid language plpgsql security definer set search_path=public as $$
declare sent uuid; subject uuid; listing uuid; label text; v_reason text:=trim(coalesce(p_reason,'')); report public.user_reports;
begin
  if not public.is_admin() then raise exception 'Se requiere una cuenta administradora'; end if;
  if p_action not in ('dismiss_publication','dismiss_user') and length(v_reason) not between 2 and 1000 then raise exception 'Indica un motivo de 2 a 1000 caracteres'; end if;
  case p_action
  when 'dismiss_publication' then perform public.admin_resolve_report('PUBLICATION',p_target,'DISMISSED',null); return null;
  when 'dismiss_user' then perform public.admin_resolve_report('USER',p_target,'DISMISSED',null); return null;
  when 'remove_reported_publication' then
    select publication_id into strict listing from public.publication_reports where id=p_target and status='OPEN' for update;
  when 'remove_publication' then listing:=p_target;
  when 'remove_loan' then
    update public.loan_requests set status='CANCELLED' where id=p_target and status='OPEN' returning requester_id,title into strict subject,label;
    update public.loan_offers set status='CANCELLED' where loan_request_id=p_target and status='PENDING';
    sent:=public.moderation_message(subject,'Solicitud de préstamo retirada · '||label||E'\n'||v_reason);
  when 'warn_user','delete_user','warn_profile','delete_profile' then
    if p_action in ('warn_user','delete_user') then
      select * into strict report from public.user_reports where id=p_target and status='OPEN' for update;
      subject:=report.reported_user_id;
    else
      subject:=p_target;
    end if;
    perform 1 from public.profiles where id=subject and retired_at is null for update;
    if not found or exists(select 1 from public.user_roles where user_id=subject) then raise exception 'Cuenta no disponible para esta acción'; end if;
    if p_action in ('warn_user','delete_user') then
      perform public.admin_resolve_report('USER',p_target,'RESOLVED',v_reason);
    end if;
    if p_action in ('warn_user','warn_profile') then sent:=public.moderation_message(subject,'Advertencia de administración'||E'\n'||v_reason);
    else
      insert into public.account_retirements(user_id,requested_by,reason) values(subject,auth.uid(),v_reason);
      sent:=public.moderation_message(subject,'Baja de cuenta. Si tienes operaciones activas, tu acceso continuará hasta su cierre.'||E'\n'||v_reason);
      update public.publications set removed_at=now(),removed_by=auth.uid(),removal_reason=v_reason,status='COMPLETED',completed_at=coalesce(completed_at,now()) where owner_id=subject and removed_at is null;
      update public.publication_reports set status='RESOLVED',resolved_at=now(),resolved_by=auth.uid(),resolution=v_reason where status='OPEN' and publication_id in(select id from public.publications where owner_id=subject);
      update public.transaction_requests set status='REJECTED' where subject in(buyer_id,seller_id) and status='PENDING';
      update public.loan_requests set status='CANCELLED' where requester_id=subject and status='OPEN';
      update public.loan_offers o set status='CANCELLED' where o.status='PENDING' and (lender_id=subject or exists(select 1 from public.loan_requests r where r.id=o.loan_request_id and r.requester_id=subject));
      update public.user_reports set status='RESOLVED',resolved_by=auth.uid(),resolved_at=now(),resolution=v_reason where reported_user_id=subject and status='OPEN';
      perform public.finish_account_retirement(subject);
    end if;
  else raise exception 'Acción desconocida';
  end case;
  if listing is not null then
    update public.publications set removed_at=now(),removed_by=auth.uid(),removal_reason=v_reason,status='COMPLETED',completed_at=coalesce(completed_at,now())
      where id=listing and removed_at is null returning owner_id,title into strict subject,label;
    update public.transaction_requests set status='REJECTED' where publication_id=listing and status='PENDING';
    update public.publication_reports set status='RESOLVED',resolved_at=now(),resolved_by=auth.uid(),resolution=v_reason where publication_id=listing and status='OPEN';
    sent:=public.moderation_message(subject,'Publicación retirada · '||label||E'\n'||v_reason);
  end if;
  insert into public.admin_actions(admin_id,action_type,target_type,target_id,reason) values(auth.uid(),upper(p_action),'MODERATION',p_target,nullif(v_reason,''));
  return sent;
exception when no_data_found then
  raise exception 'El elemento ya fue atendido o dejó de estar disponible';
end $$;
revoke all on function public.admin_moderate(text,uuid,text) from public,anon;
grant execute on function public.admin_moderate(text,uuid,text) to authenticated;

create or replace function public.search_public_profiles(p_query text)
returns table(id uuid,name text,email text,career_id uuid,rating_average numeric,avatar_url text)
language sql stable security definer set search_path=public as $$
  select p.id,p.name,p.email,p.career_id,p.rating_average,p.avatar_url
  from public.profiles p
  where auth.uid() is not null and p.id <> auth.uid() and p.retired_at is null
    and lower(trim(p.email)) <> 'administracion@itesa.edu.mx'
    and not exists(select 1 from public.user_roles r where r.user_id=p.id and r.role='ADMIN')
    and not public.users_blocked_between(auth.uid(),p.id)
    and (p.name ilike '%'||trim(p_query)||'%' or p.email ilike '%'||trim(p_query)||'%')
  order by p.name limit 20
$$;

create or replace function public.protect_chat_participants() returns trigger language plpgsql as $$
begin
  if (new.participant_a,new.participant_b,new.transaction_request_id,new.loan_request_id)
     is distinct from (old.participant_a,old.participant_b,old.transaction_request_id,old.loan_request_id) then
    raise exception 'Los participantes y el origen de un chat son permanentes';
  end if;
  if new.admin_sender_id is distinct from old.admin_sender_id then
    if old.admin_sender_id is not null or new.admin_sender_id is distinct from auth.uid()
       or auth.uid() not in (old.participant_a,old.participant_b) or not public.is_admin()
       or old.transaction_request_id is not null or old.loan_request_id is not null then
      raise exception 'Conversación administrativa inválida';
    end if;
  end if;
  return new;
end $$;

create or replace function public.moderation_message(recipient uuid, body text) returns uuid
language plpgsql security definer set search_path=public as $$
declare
  administrator uuid := auth.uid();
  thread public.chats%rowtype;
  sent uuid;
begin
  if not public.is_admin() or recipient is null or recipient=administrator then
    raise exception 'Destinatario no válido';
  end if;
  -- Serializa la elección del hilo incluso cuando aún no existe.
  perform 1 from public.profiles p where p.id=recipient for update;
  if not found then raise exception 'Destinatario no disponible'; end if;
  select c.* into thread from public.chats c
  where ((c.participant_a=administrator and c.participant_b=recipient)
      or (c.participant_b=administrator and c.participant_a=recipient))
    and c.transaction_request_id is null and c.loan_request_id is null
    and (c.admin_sender_id=administrator or c.admin_sender_id is null)
  order by (c.admin_sender_id is not null) desc,c.updated_at desc,c.id
  limit 1 for update;
  if not found then
    insert into public.chats(participant_a,participant_b,admin_sender_id)
      values(administrator,recipient,administrator) returning * into thread;
  elsif thread.admin_sender_id is null then
    update public.chats set admin_sender_id=administrator where id=thread.id;
  end if;
  delete from public.chat_hidden_users h where h.chat_id=thread.id and h.user_id in (recipient,administrator);
  insert into public.messages(chat_id,sender_id,content) values(thread.id,administrator,body) returning id into sent;
  return sent;
end $$;
revoke all on function public.moderation_message(uuid,text) from public,anon,authenticated;

do $verify$
declare
  handler regprocedure := to_regprocedure('public.admin_moderate(text,uuid,text)');
begin
  if handler is null or not has_function_privilege('authenticated', handler, 'EXECUTE')
     or (select proargnames from pg_proc where oid=handler)
        is distinct from array['p_action','p_target','p_reason'] then
    raise exception 'No se pudo habilitar la función que usa el botón Advertencia';
  end if;
end $verify$;
notify pgrst, 'reload schema';
commit;
