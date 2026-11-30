create or replace function public.assert_chat_can_be_hidden()
returns trigger language plpgsql security definer set search_path = public as $$
declare request_row public.transaction_requests; transaction_row public.transactions; loan_row public.loans; allowed boolean := false;
begin
  if new.user_id <> auth.uid() then raise exception 'No puedes ocultar un chat ajeno'; end if;
  if not exists (select 1 from public.chats where id = new.chat_id and auth.uid() in (participant_a, participant_b)) then
    raise exception 'Solo puedes ocultar tus propias conversaciones';
  end if;
  if exists (select 1 from public.chats where id = new.chat_id and transaction_request_id is null and loan_request_id is null) then
    return new;
  end if;
  select r.* into request_row from public.chats c join public.transaction_requests r on r.id=c.transaction_request_id where c.id=new.chat_id;
  if found then
    if request_row.status = 'REJECTED' then allowed := true; end if;
    select t.* into transaction_row from public.transactions t where t.request_id=request_row.id;
    if transaction_row.status = 'CANCELLED' then allowed := true; end if;
    if transaction_row.status = 'COMPLETED' and exists(select 1 from public.ratings where transaction_id=transaction_row.id and rater_id=new.user_id) then allowed := true; end if;
  else
    select l.* into loan_row from public.chats c join public.loans l on l.loan_request_id=c.loan_request_id where c.id=new.chat_id;
    if loan_row.status in ('CANCELLED','CLOSED') then allowed := true; end if;
  end if;
  if not allowed then raise exception 'Esta conversación no puede ocultarse mientras la operación siga activa'; end if;
  return new;
end;
$$;
