begin;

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

notify pgrst, 'reload schema';
commit;
