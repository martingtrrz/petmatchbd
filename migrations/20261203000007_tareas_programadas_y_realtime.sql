-- =====================================================================
-- PetMatch · Migración 007 · Tareas programadas idempotentes y Realtime
-- SRS: RF-42, 45, 57, 59, 60 · RN-07, 12 · R-07 · RNF-24
-- =====================================================================

-- =====================================================================
-- 1. Tarea programada maestra (invocada por la API Node.js, R-07)
--    Ejecutarla dos veces seguidas con los mismos datos no crea duplicados (RNF-24).
-- =====================================================================
create or replace function public.ejecutar_tareas_programadas()
returns table (
  hitos_disponibles    integer,
  recordatorios_hito   integer,
  hitos_vencidos       integer,
  donaciones_expiradas integer
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hoy   date := public.hoy_sonora();
  v_prev  text := current_setting('app.actor_sistema', true);
  v_disp  integer := 0;
  v_rec   integer := 0;
  v_venc  integer := 0;
  v_don   integer := 0;
begin
  perform set_config('app.actor_sistema', 'true', true);

  -- 1. Pasar a "disponible" los hitos cuya fecha ya llegó y no han vencido (RN-12)
  with act as (
    update public.hitos
    set estado = 'disponible'
    where estado = 'pendiente'
      and fecha_programada <= v_hoy
      and v_hoy <= fecha_programada + 3
    returning id
  )
  select count(*) into v_disp from act;

  -- 2. Recordatorios push de hitos: 1 día antes y el día del hito (RF-42, RNF-24)
  with ins as (
    insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos, dedupe_key)
    select
      a.adoptante_id,
      'push',
      'recordatorio_hito',
      case
        when h.fecha_programada = v_hoy + 1 then 'Mañana toca seguimiento'
        else 'Hoy toca seguimiento'
      end,
      case
        when h.fecha_programada = v_hoy + 1
          then format('Mañana se cumple el hito de %s días de %s. Prepárate para subir su foto.', h.dias, m.nombre)
        else format('Hoy se cumple el hito de %s días de %s. Regístralo en PetMatch.', h.dias, m.nombre)
      end,
      jsonb_build_object('hito_id', h.id, 'adopcion_id', a.id, 'dias', h.dias),
      case
        when h.fecha_programada = v_hoy + 1 then 'hito_rec_1d:' || h.id
        else 'hito_rec_0d:' || h.id
      end
    from public.hitos h
    join public.adopciones a on a.id = h.adopcion_id
    join public.mascotas m on m.id = a.mascota_id
    where h.estado in ('pendiente', 'disponible')
      and h.fecha_programada in (v_hoy, v_hoy + 1)
    on conflict (dedupe_key) do nothing
    returning id
  )
  select count(*) into v_rec from ins;

  -- 3. Marcar vencidos si pasaron > 3 días naturales sin registro (RF-45, RN-12)
  --    El trigger hitos_despues genera automáticamente la alerta al refugio sin duplicar.
  with venc as (
    update public.hitos
    set estado = 'vencido',
        vencido_en = now()
    where estado in ('pendiente', 'disponible')
      and v_hoy > fecha_programada + 3
    returning id
  )
  select count(*) into v_venc from venc;

  -- 4. Expirar donaciones pendientes después de 30 minutos sin confirmación (RN-07)
  with exp as (
    update public.donaciones
    set estado = 'fallida',
        motivo_fallo = 'Tiempo de espera agotado sin confirmación de Stripe.'
    where estado = 'pendiente'
      and expira_en <= now()
    returning id
  )
  select count(*) into v_don from exp;

  perform set_config('app.actor_sistema', coalesce(v_prev, ''), true);

  return query select v_disp, v_rec, v_venc, v_don;
end;
$$;

-- Solo el backend (service_role / postgres) puede invocar la tarea programada.
revoke all on function public.ejecutar_tareas_programadas() from public, anon, authenticated;
grant execute on function public.ejecutar_tareas_programadas() to service_role;

-- =====================================================================
-- 2. Supabase Realtime: actualización en <= 5 s sin recargar (RF-57, 59, 60)
-- =====================================================================
do $$
declare
  v_tabla text;
begin
  foreach v_tabla in array array[
    'refugios',
    'solicitudes_adopcion',
    'entrevistas',
    'contratos',
    'hitos',
    'mascotas',
    'notificaciones'
  ] loop
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = v_tabla
    ) then
      execute format('alter publication supabase_realtime add table public.%I', v_tabla);
    end if;
  end loop;
end $$;
