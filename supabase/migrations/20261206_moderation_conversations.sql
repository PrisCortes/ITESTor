begin;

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

notify pgrst, 'reload schema';
commit;
