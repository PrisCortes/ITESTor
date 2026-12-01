-- Consulta únicamente el rol del usuario autenticado mediante auth.uid().
grant execute on function public.is_admin() to authenticated;
