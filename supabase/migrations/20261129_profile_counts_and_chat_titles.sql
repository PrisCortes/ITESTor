-- Cuenta personas distintas, aunque hayan participado en varias operaciones.
create or replace function public.profile_rater_count(p_profile_id uuid)
returns bigint
language sql stable security definer set search_path = ''
as $$
  select count(distinct r.rater_id)
  from public.ratings r
  where r.rated_id = p_profile_id
    and auth.uid() is not null
    and (p_profile_id = auth.uid() or not public.users_blocked_between(auth.uid(), p_profile_id));
$$;

revoke all on function public.profile_rater_count(uuid) from public, anon;
grant execute on function public.profile_rater_count(uuid) to authenticated;

-- El comprador conserva el título de su operación cuando el artículo sale del catálogo.
create or replace function public.completed_chat_product_titles(p_chat_ids uuid[])
returns table (chat_id uuid, title text)
language sql stable security definer set search_path = ''
as $$
  select c.id, p.title
  from public.chats c
  join public.transaction_requests r on r.id = c.transaction_request_id
  join public.publications p on p.id = r.publication_id
  where c.id = any(p_chat_ids) and auth.uid() in (c.participant_a, c.participant_b)
    and public.is_active_user() and p.status = 'COMPLETED'
    and not public.users_blocked_between(c.participant_a, c.participant_b);
$$;

revoke all on function public.completed_chat_product_titles(uuid[]) from public, anon;
grant execute on function public.completed_chat_product_titles(uuid[]) to authenticated;
