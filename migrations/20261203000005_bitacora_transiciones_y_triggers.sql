-- =====================================================================
-- PetMatch · Migración 005 · Bitácora inmutable, transiciones y triggers
-- SRS: RF-10, 14-18, 22, 33, 37-41, 45, 47-48, 57-61
--      RN-01, 02, 04, 06, 07, 11, 12, 14, 17 · RNF-24, 31
--      + programación automática de recordatorios de entrevistas
-- =====================================================================

-- =====================================================================
-- 1. bitacora: historial de cambios inmutable (RF-61, RNF-31)
-- =====================================================================
create type public.entidad_bitacora as enum (
  'refugio',
  'mascota',
  'solicitud_adopcion',
  'hito',
  'donacion',
  'entrevista'
);

create table public.bitacora (
  id              uuid primary key default gen_random_uuid(),
  entidad         public.entidad_bitacora not null,
  entidad_id      uuid not null,
  estado_anterior text,
  estado_nuevo    text not null,
  motivo          text,
  usuario_id      uuid references public.perfiles (id) on delete set null,
  es_sistema      boolean not null default false,
  ocurrido_en     timestamptz not null default now()
);
comment on table public.bitacora is 'Registro de auditoría de cambios de estado. Inmutable (RF-61, RNF-31).';

create index bitacora_entidad_fecha_idx on public.bitacora (entidad, ocurrido_en desc);
create index bitacora_registro_idx      on public.bitacora (entidad_id, ocurrido_en desc);

alter table public.bitacora enable row level security;

-- RNF-31: ningún rol (ni super_admin ni sistema desde la app) puede editar o borrar.
revoke update, delete, truncate on public.bitacora from public, anon, authenticated;

create or replace function public.bloquear_mutacion_bitacora()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'La bitácora es inmutable: no se puede editar ni eliminar (RNF-31).' using errcode = '42501';
end;
$$;

create trigger bitacora_inmutable
  before update or delete on public.bitacora
  for each row execute function public.bloquear_mutacion_bitacora();

create or replace function public.registrar_bitacora(
  p_entidad    public.entidad_bitacora,
  p_entidad_id uuid,
  p_anterior   text,
  p_nuevo      text,
  p_motivo     text default null,
  p_usuario_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_sistema boolean := coalesce(current_setting('app.actor_sistema', true) = 'true', false);
  v_actor   uuid    := case when v_sistema then null else coalesce(p_usuario_id, auth.uid()) end;
begin
  insert into public.bitacora (entidad, entidad_id, estado_anterior, estado_nuevo, motivo, usuario_id, es_sistema)
  values (p_entidad, p_entidad_id, p_anterior, p_nuevo, p_motivo, v_actor, (v_sistema or v_actor is null));
end;
$$;

-- Helper: fecha actual en San Luis Río Colorado, Sonora (sin horario de verano).
create or replace function public.hoy_sonora()
returns date
language sql
stable
set search_path = ''
as $$
  select (now() at time zone 'America/Hermosillo')::date;
$$;

-- =====================================================================
-- 2. Refugios: máquina de estados (RN-01), rol admin (RF-14) y Stripe (RF-48)
-- =====================================================================
create or replace function public.trg_refugios_antes_update()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.estado is distinct from old.estado then
    if not (
      (old.estado = 'correo_por_confirmar'            and new.estado = 'pendiente_verificacion') or
      (old.estado = 'pendiente_verificacion'          and new.estado in ('activo', 'rechazado', 'informacion_adicional_requerida')) or
      (old.estado = 'informacion_adicional_requerida' and new.estado = 'pendiente_verificacion') or
      (old.estado = 'activo'                          and new.estado = 'suspendido') or
      (old.estado = 'suspendido'                      and new.estado = 'activo')
    ) then
      raise exception 'Transición de estado de refugio no permitida: % -> % (RN-01).', old.estado, new.estado using errcode = '23514';
    end if;

    if new.estado = 'pendiente_verificacion' then
      if not public.refugio_documentacion_completa(new.id) then
        raise exception 'Faltan documentos obligatorios o el mínimo de 3 fotos del refugio (RF-09).' using errcode = '23514';
      end if;
      new.enviada_en    := coalesce(new.enviada_en, now());
      new.motivo_estado := null;
    elsif new.estado = 'activo' then
      if old.estado = 'pendiente_verificacion' then
        new.resuelta_en := now();
      end if;
      new.motivo_estado := null;
    elsif new.estado = 'rechazado' then
      new.resuelta_en := now();
    end if;
  end if;

  return new;
end;
$$;

create trigger refugios_antes_update
  before update on public.refugios
  for each row execute function public.trg_refugios_antes_update();

create or replace function public.trg_refugios_despues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ap record;
begin
  -- Bitácora
  if tg_op = 'INSERT' then
    perform public.registrar_bitacora('refugio', new.id, null, new.estado::text, new.motivo_estado, new.responsable_id);
  elsif new.estado is distinct from old.estado then
    perform public.registrar_bitacora('refugio', new.id, old.estado::text, new.estado::text, new.motivo_estado, null);

    -- RF-59: avisar a Super Admin al llegar solicitud a pendiente_verificacion
    if new.estado = 'pendiente_verificacion' then
      insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos)
      select p.id, 'panel', 'nueva_solicitud_refugio',
             'Nueva solicitud de refugio',
             format('%s (%s) envió su solicitud de registro.', new.nombre, new.ciudad),
             jsonb_build_object('refugio_id', new.id)
      from public.perfiles p
      where p.rol = 'super_admin';
    end if;

    -- RF-14 + RF-57: al aprobar, pasa a admin_refugio y se notifica por panel y correo
    if new.estado = 'activo' and old.estado = 'pendiente_verificacion' then
      update public.perfiles set rol = 'admin_refugio' where id = new.responsable_id and rol = 'representante';
    end if;

    if new.estado in ('activo', 'rechazado', 'informacion_adicional_requerida')
       and old.estado = 'pendiente_verificacion' then
      insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos)
      values
        (
          new.responsable_id, 'panel', 'solicitud_refugio_resuelta',
          case new.estado
            when 'activo' then '¡Tu refugio fue aprobado!'
            when 'rechazado' then 'Solicitud de refugio rechazada'
            else 'Se requiere información adicional'
          end,
          coalesce(new.motivo_estado, 'Ya puedes publicar mascotas y gestionar adopciones desde tu panel.'),
          jsonb_build_object('refugio_id', new.id, 'estado', new.estado)
        ),
        (
          new.responsable_id, 'correo', 'solicitud_refugio_resuelta',
          case new.estado
            when 'activo' then 'PetMatch: tu refugio fue aprobado'
            when 'rechazado' then 'PetMatch: resultado de tu solicitud'
            else 'PetMatch: información adicional requerida'
          end,
          coalesce(new.motivo_estado, 'Tu refugio fue aprobado. Ya puedes entrar al panel de administración.'),
          jsonb_build_object('refugio_id', new.id, 'estado', new.estado)
        );
    end if;
  end if;

  -- RF-48: al desvincular Stripe, cancelar apadrinamientos activos y avisar a donantes
  if tg_op = 'UPDATE' and old.stripe_account_id is not null and new.stripe_account_id is null then
    for v_ap in
      update public.apadrinamientos
      set estado = 'cancelado',
          cancelado_en = now(),
          motivo_cancelacion = 'El refugio desvinculó su cuenta de Stripe.'
      where refugio_id = new.id
        and estado in ('pendiente', 'activo')
      returning id, donante_id
    loop
      insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos)
      values
        (v_ap.donante_id, 'panel', 'apadrinamiento_cancelado', 'Apadrinamiento cancelado',
         format('%s desvinculó su cuenta de pagos. Ya no se harán cargos.', new.nombre),
         jsonb_build_object('apadrinamiento_id', v_ap.id, 'refugio_id', new.id)),
        (v_ap.donante_id, 'push', 'apadrinamiento_cancelado', 'Apadrinamiento cancelado',
         format('%s desvinculó su cuenta de pagos. Ya no se harán cargos.', new.nombre),
         jsonb_build_object('apadrinamiento_id', v_ap.id, 'refugio_id', new.id));
    end loop;
  end if;

  return null;
end;
$$;

create trigger refugios_despues
  after insert or update on public.refugios
  for each row execute function public.trg_refugios_despues();

-- =====================================================================
-- 3. Mascotas: refugio activo (RN-02), transiciones (RN-04) y borrado (RF-22)
-- =====================================================================
create or replace function public.trg_mascotas_antes()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_ref_estado public.estado_refugio;
begin
  if tg_op = 'INSERT' then
    select estado into v_ref_estado from public.refugios where id = new.refugio_id;
    if v_ref_estado <> 'activo' then
      raise exception 'Solo un refugio Activo puede publicar mascotas (RN-02).' using errcode = '23514';
    end if;
    return new;
  end if;

  if new.estado is distinct from old.estado then
    if not (
      (old.estado = 'disponible'          and new.estado = 'en_proceso_adopcion') or
      (old.estado = 'en_proceso_adopcion' and new.estado in ('adoptada', 'disponible'))
    ) then
      raise exception 'Transición de estado de mascota no permitida: % -> % (RN-04).', old.estado, new.estado using errcode = '23514';
    end if;
  end if;

  -- RF-22: no eliminar si tiene adopción aprobada o concretada
  if new.eliminada_en is not null and old.eliminada_en is null then
    if old.estado in ('en_proceso_adopcion', 'adoptada')
       or exists (select 1 from public.solicitudes_adopcion where mascota_id = old.id and estado = 'aprobada') then
      raise exception 'No se puede eliminar una mascota con adopción aprobada o concretada (RF-22).' using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

create trigger mascotas_antes
  before insert or update on public.mascotas
  for each row execute function public.trg_mascotas_antes();

create or replace function public.trg_mascotas_bitacora()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    perform public.registrar_bitacora('mascota', new.id, null, new.estado::text, null, null);
  elsif new.estado is distinct from old.estado then
    perform public.registrar_bitacora('mascota', new.id, old.estado::text, new.estado::text, null, null);
  end if;
  return null;
end;
$$;

create trigger mascotas_bitacora
  after insert or update on public.mascotas
  for each row execute function public.trg_mascotas_bitacora();

-- =====================================================================
-- 4. Solicitudes de adopción: RF-32, 33, 37, 40 · RN-06, 11
-- =====================================================================
create or replace function public.trg_solicitudes_antes()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_m record;
  v_r public.estado_refugio;
begin
  if tg_op = 'INSERT' then
    select id, refugio_id, estado, eliminada_en into v_m from public.mascotas where id = new.mascota_id;
    select estado into v_r from public.refugios where id = v_m.refugio_id;
    if v_r <> 'activo' or v_m.eliminada_en is not null or v_m.estado <> 'disponible' then
      raise exception 'La mascota ya no está disponible para adopción (RF-33, RN-02).' using errcode = '23514';
    end if;
    new.refugio_id := v_m.refugio_id;
    return new;
  end if;

  if new.estado is distinct from old.estado then
    if not (
      (old.estado = 'pendiente' and new.estado in ('aprobada', 'rechazada')) or
      (old.estado = 'aprobada'  and new.estado = 'cancelada')
    ) then
      raise exception 'Transición de solicitud no permitida: % -> % (RN-06).', old.estado, new.estado using errcode = '23514';
    end if;

    if new.estado = 'aprobada' then
      select estado, eliminada_en into v_m from public.mascotas where id = new.mascota_id;
      if v_m.eliminada_en is not null or v_m.estado <> 'disponible' then
        raise exception 'La mascota no está disponible para aprobar la solicitud.' using errcode = '23514';
      end if;
    end if;

    new.resuelta_en  := coalesce(new.resuelta_en, now());
    new.resuelta_por := coalesce(new.resuelta_por, auth.uid());
  end if;

  return new;
end;
$$;

create trigger solicitudes_antes
  before insert or update on public.solicitudes_adopcion
  for each row execute function public.trg_solicitudes_antes();

create or replace function public.trg_solicitudes_despues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_mascota_nombre text;
  v_admin_id       uuid;
  v_titulo         text;
  v_cuerpo         text;
begin
  select m.nombre, r.responsable_id
    into v_mascota_nombre, v_admin_id
  from public.mascotas m
  join public.refugios r on r.id = m.refugio_id
  where m.id = new.mascota_id;

  if tg_op = 'INSERT' then
    perform public.registrar_bitacora('solicitud_adopcion', new.id, null, new.estado::text, null, new.adoptante_id);
    insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos)
    values (
      v_admin_id, 'panel', 'nueva_solicitud_adopcion',
      'Nueva solicitud de adopción',
      format('Recibiste una solicitud para adoptar a %s.', v_mascota_nombre),
      jsonb_build_object('solicitud_id', new.id, 'mascota_id', new.mascota_id)
    );
    return null;
  end if;

  if new.estado is distinct from old.estado then
    perform public.registrar_bitacora('solicitud_adopcion', new.id, old.estado::text, new.estado::text, new.motivo_decision, new.resuelta_por);

    if new.estado = 'aprobada' then
      update public.mascotas set estado = 'en_proceso_adopcion' where id = new.mascota_id and estado = 'disponible';
      v_titulo := '¡Tu solicitud fue aprobada!';
      v_cuerpo := format('El refugio aprobó tu solicitud para adoptar a %s.', v_mascota_nombre);
    elsif new.estado = 'rechazada' then
      v_titulo := 'Solicitud rechazada';
      v_cuerpo := format('Tu solicitud por %s fue rechazada: %s', v_mascota_nombre, new.motivo_decision);
    elsif new.estado = 'cancelada' then
      -- RF-40: si se cancela antes de la entrega, la mascota regresa a disponible
      if not exists (select 1 from public.adopciones where mascota_id = new.mascota_id) then
        update public.mascotas set estado = 'disponible' where id = new.mascota_id and estado = 'en_proceso_adopcion';
      end if;
      update public.entrevistas
      set estado = 'cancelada',
          motivo_cancelacion = new.motivo_decision
      where solicitud_id = new.id and estado = 'programada';
      v_titulo := 'Adopción cancelada';
      v_cuerpo := format('La adopción de %s fue cancelada: %s', v_mascota_nombre, new.motivo_decision);
    end if;

    insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos)
    values
      (new.adoptante_id, 'panel', 'solicitud_adopcion_resuelta', v_titulo, v_cuerpo, jsonb_build_object('solicitud_id', new.id)),
      (new.adoptante_id, 'push',  'solicitud_adopcion_resuelta', v_titulo, v_cuerpo, jsonb_build_object('solicitud_id', new.id));
  end if;

  return null;
end;
$$;

create trigger solicitudes_despues
  after insert or update on public.solicitudes_adopcion
  for each row execute function public.trg_solicitudes_despues();

-- =====================================================================
-- 5. Contratos: solo sobre solicitud aprobada + aviso al adoptante (RF-38, 58)
-- =====================================================================
create or replace function public.trg_contratos_antes()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_sol public.solicitudes_adopcion;
begin
  select * into v_sol from public.solicitudes_adopcion where id = new.solicitud_id;
  if v_sol.estado <> 'aprobada' then
    raise exception 'El contrato solo se genera sobre una solicitud aprobada (RF-38).' using errcode = '23514';
  end if;
  new.refugio_id   := v_sol.refugio_id;
  new.mascota_id   := v_sol.mascota_id;
  new.adoptante_id := v_sol.adoptante_id;
  return new;
end;
$$;

create trigger contratos_antes
  before insert on public.contratos
  for each row execute function public.trg_contratos_antes();

create or replace function public.trg_contratos_despues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos)
  values
    (new.adoptante_id, 'panel', 'contrato_disponible', 'Contrato disponible', 'Ya puedes consultar tu contrato de adopción.', jsonb_build_object('contrato_id', new.id, 'solicitud_id', new.solicitud_id)),
    (new.adoptante_id, 'push',  'contrato_disponible', 'Contrato disponible', 'Ya puedes consultar tu contrato de adopción.', jsonb_build_object('contrato_id', new.id, 'solicitud_id', new.solicitud_id));
  return null;
end;
$$;

create trigger contratos_despues
  after insert on public.contratos
  for each row execute function public.trg_contratos_despues();

-- =====================================================================
-- 6. Adopciones (entregas): RF-39, RF-41, RN-04, RN-11, RN-12
-- =====================================================================
create or replace function public.trg_adopciones_antes()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_sol public.solicitudes_adopcion;
begin
  select * into v_sol from public.solicitudes_adopcion where id = new.solicitud_id;
  if v_sol.estado <> 'aprobada' then
    raise exception 'Solo se puede entregar una solicitud aprobada (RF-39).' using errcode = '23514';
  end if;
  new.mascota_id   := v_sol.mascota_id;
  new.refugio_id   := v_sol.refugio_id;
  new.adoptante_id := v_sol.adoptante_id;
  return new;
end;
$$;

create trigger adopciones_antes
  before insert on public.adopciones
  for each row execute function public.trg_adopciones_antes();

create or replace function public.trg_adopciones_despues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hoy   date := public.hoy_sonora();
  v_dias  smallint;
  v_fecha date;
  v_est   public.estado_hito;
  v_prev  text := current_setting('app.actor_sistema', true);
begin
  -- 1. Mascota pasa a adoptada (RN-04)
  update public.mascotas set estado = 'adoptada' where id = new.mascota_id;

  -- 2. Cerrar demás solicitudes pendientes y cancelar sus entrevistas (RN-11)
  perform set_config('app.actor_sistema', 'true', true);

  update public.solicitudes_adopcion
  set estado = 'rechazada',
      motivo_decision = 'La mascota ya fue entregada en adopción a otro hogar.'
  where mascota_id = new.mascota_id
    and id <> new.solicitud_id
    and estado = 'pendiente';

  update public.entrevistas
  set estado = 'cancelada',
      motivo_cancelacion = 'La mascota fue entregada en adopción a otro hogar.'
  where solicitud_id in (
      select id from public.solicitudes_adopcion
      where mascota_id = new.mascota_id and id <> new.solicitud_id
    )
    and estado = 'programada';

  -- 3. Generar los 5 hitos fijos: 7, 30, 90, 180, 365 días (RF-41, RN-12)
  foreach v_dias in array array[7, 30, 90, 180, 365] loop
    v_fecha := new.fecha_entrega + v_dias;
    if v_hoy < v_fecha then
      v_est := 'pendiente';
    elsif v_hoy <= v_fecha + 3 then
      v_est := 'disponible';
    else
      v_est := 'vencido';
    end if;

    insert into public.hitos (adopcion_id, dias, fecha_programada, estado, vencido_en)
    values (new.id, v_dias, v_fecha, v_est, case when v_est = 'vencido' then now() else null end)
    on conflict (adopcion_id, dias) do nothing;
  end loop;

  perform set_config('app.actor_sistema', coalesce(v_prev, ''), true);
  return null;
end;
$$;

create trigger adopciones_despues
  after insert on public.adopciones
  for each row execute function public.trg_adopciones_despues();

-- =====================================================================
-- 7. Hitos: máquina de estados (RN-12, RF-43, RF-45) y alerta al refugio
-- =====================================================================
create or replace function public.trg_hitos_antes_update()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_hoy date := public.hoy_sonora();
begin
  if new.estado is distinct from old.estado then
    -- Si estaba vencido y el adoptante lo registra, queda "completado_con_retraso" (RF-45)
    if old.estado = 'vencido' and new.estado = 'completado' then
      new.estado := 'completado_con_retraso';
    end if;

    if not (
      (old.estado = 'pendiente'  and new.estado in ('disponible', 'vencido')) or
      (old.estado = 'disponible' and new.estado in ('completado', 'vencido')) or
      (old.estado = 'vencido'    and new.estado = 'completado_con_retraso')
    ) then
      raise exception 'Transición de hito no permitida: % -> % (RN-12).', old.estado, new.estado using errcode = '23514';
    end if;

    if new.estado in ('completado', 'completado_con_retraso') then
      if v_hoy < old.fecha_programada then
        raise exception 'El hito aún no puede registrarse antes de su fecha (RN-12).' using errcode = '23514';
      end if;
      new.completado_en := coalesce(new.completado_en, now());
    elsif new.estado = 'vencido' then
      new.vencido_en := coalesce(new.vencido_en, now());
    end if;
  end if;

  return new;
end;
$$;

create trigger hitos_antes_update
  before update on public.hitos
  for each row execute function public.trg_hitos_antes_update();

create or replace function public.trg_hitos_despues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_info record;
begin
  if tg_op = 'INSERT' then
    perform public.registrar_bitacora('hito', new.id, null, new.estado::text, null, null);
  elsif new.estado is distinct from old.estado then
    perform public.registrar_bitacora('hito', new.id, old.estado::text, new.estado::text, null, null);
  end if;

  -- RF-45 y RF-59: alerta al Admin de Refugio cuando un hito vence (idempotente)
  if new.estado = 'vencido' and new.alerta_vencido_generada_en is null then
    select r.responsable_id, m.nombre as mascota_nombre
      into v_info
    from public.adopciones a
    join public.refugios r on r.id = a.refugio_id
    join public.mascotas m on m.id = a.mascota_id
    where a.id = new.adopcion_id;

    insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos, dedupe_key)
    values (
      v_info.responsable_id, 'panel', 'hito_vencido',
      'Hito de seguimiento vencido',
      format('El hito de %s días de %s está vencido.', new.dias, v_info.mascota_nombre),
      jsonb_build_object('hito_id', new.id, 'adopcion_id', new.adopcion_id),
      'hito_vencido:' || new.id
    )
    on conflict (dedupe_key) do nothing;

    update public.hitos set alerta_vencido_generada_en = now() where id = new.id and alerta_vencido_generada_en is null;
  end if;

  return null;
end;
$$;

create trigger hitos_despues
  after insert or update on public.hitos
  for each row execute function public.trg_hitos_despues();

-- =====================================================================
-- 8. Entrevistas: validación, bitácora y recordatorios automáticos
--    (día anterior 12:00 p. m. hora de Sonora y 3 horas antes)
-- =====================================================================
create or replace function public.trg_entrevistas_antes()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_sol public.solicitudes_adopcion;
  v_hito_adopcion uuid;
  v_sol_adopcion  uuid;
begin
  if tg_op = 'INSERT' then
    select * into v_sol from public.solicitudes_adopcion where id = new.solicitud_id;
    if new.tipo = 'adopcion' and v_sol.estado <> 'pendiente' then
      raise exception 'La entrevista de adopción solo se agenda sobre una solicitud pendiente.' using errcode = '23514';
    end if;

    if new.tipo = 'hito' then
      select h.adopcion_id, a.solicitud_id
        into v_hito_adopcion, v_sol_adopcion
      from public.hitos h
      join public.adopciones a on a.id = h.adopcion_id
      where h.id = new.hito_id;
      if v_sol_adopcion is distinct from new.solicitud_id then
        raise exception 'El hito no corresponde a la solicitud indicada.' using errcode = '23514';
      end if;
    end if;

    new.refugio_id          := v_sol.refugio_id;
    new.adoptante_id        := v_sol.adoptante_id;
    new.direccion_domicilio := v_sol.direccion_domicilio;
    return new;
  end if;

  if new.estado is distinct from old.estado then
    if not (old.estado = 'programada' and new.estado in ('realizada', 'cancelada')) then
      raise exception 'Transición de entrevista no permitida: % -> %.', old.estado, new.estado using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

create trigger entrevistas_antes
  before insert or update on public.entrevistas
  for each row execute function public.trg_entrevistas_antes();

create or replace function public.trg_entrevistas_despues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_mascota     text;
  v_fecha_txt   text;
  v_hora_txt    text;
  v_dia_antes   timestamptz;
  v_tres_horas  timestamptz;
  v_ver         text;
begin
  select m.nombre into v_mascota
  from public.solicitudes_adopcion s
  join public.mascotas m on m.id = s.mascota_id
  where s.id = new.solicitud_id;

  v_fecha_txt := to_char(new.fecha_hora at time zone 'America/Hermosillo', 'DD/MM/YYYY');
  v_hora_txt  := to_char(new.fecha_hora at time zone 'America/Hermosillo', 'HH12:MI AM');

  if tg_op = 'INSERT' then
    perform public.registrar_bitacora('entrevista', new.id, null, new.estado::text, null, new.agendada_por);
  elsif new.estado is distinct from old.estado then
    perform public.registrar_bitacora('entrevista', new.id, old.estado::text, new.estado::text, new.motivo_cancelacion, null);
  end if;

  -- Si se crea o cambia fecha estando programada: reprogramar recordatorios
  if (tg_op = 'INSERT' and new.estado = 'programada')
     or (tg_op = 'UPDATE' and new.estado = 'programada' and new.fecha_hora is distinct from old.fecha_hora) then

    update public.notificaciones
    set cancelada_en = now()
    where datos ->> 'entrevista_id' = new.id::text
      and tipo = 'entrevista_recordatorio'
      and enviada_en is null
      and cancelada_en is null;

    v_ver := extract(epoch from new.fecha_hora)::bigint::text;

    -- Aviso de entrevista agendada / reprogramada
    insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos, dedupe_key)
    values
      (new.adoptante_id, 'panel', 'entrevista_agendada', 'Entrevista agendada',
       format('Tienes una entrevista en tu domicilio para %s el %s a las %s.', v_mascota, v_fecha_txt, v_hora_txt),
       jsonb_build_object('entrevista_id', new.id), 'ent_ag_panel:' || new.id || ':' || v_ver),
      (new.adoptante_id, 'push',  'entrevista_agendada', 'Entrevista agendada',
       format('Tienes una entrevista en tu domicilio para %s el %s a las %s.', v_mascota, v_fecha_txt, v_hora_txt),
       jsonb_build_object('entrevista_id', new.id), 'ent_ag_push:' || new.id || ':' || v_ver)
    on conflict (dedupe_key) do nothing;

    -- Recordatorio 1: día anterior a las 12:00 p. m. (hora de Sonora)
    v_dia_antes := (((new.fecha_hora at time zone 'America/Hermosillo')::date - 1)::timestamp + time '12:00') at time zone 'America/Hermosillo';
    if v_dia_antes > now() then
      insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos, programada_para, dedupe_key)
      values (
        new.adoptante_id, 'push', 'entrevista_recordatorio',
        'Mañana tienes una entrevista',
        format('Mañana a las %s es tu entrevista en domicilio por %s.', v_hora_txt, v_mascota),
        jsonb_build_object('entrevista_id', new.id),
        v_dia_antes,
        'ent_rec_12pm:' || new.id || ':' || v_ver
      )
      on conflict (dedupe_key) do nothing;
    end if;

    -- Recordatorio 2: 3 horas antes de la entrevista
    v_tres_horas := new.fecha_hora - interval '3 hours';
    if v_tres_horas > now() then
      insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos, programada_para, dedupe_key)
      values (
        new.adoptante_id, 'push', 'entrevista_recordatorio',
        'Tu entrevista es en 3 horas',
        format('Hoy a las %s te visitará el refugio en tu domicilio por %s.', v_hora_txt, v_mascota),
        jsonb_build_object('entrevista_id', new.id),
        v_tres_horas,
        'ent_rec_3h:' || new.id || ':' || v_ver
      )
      on conflict (dedupe_key) do nothing;
    end if;
  end if;

  -- Si se cancela: cancelar recordatorios pendientes y avisar al adoptante
  if tg_op = 'UPDATE' and new.estado = 'cancelada' and old.estado = 'programada' then
    update public.notificaciones
    set cancelada_en = now()
    where datos ->> 'entrevista_id' = new.id::text
      and tipo = 'entrevista_recordatorio'
      and enviada_en is null
      and cancelada_en is null;

    insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos)
    values
      (new.adoptante_id, 'panel', 'entrevista_cancelada', 'Entrevista cancelada',
       format('Tu entrevista de %s fue cancelada: %s', v_mascota, new.motivo_cancelacion),
       jsonb_build_object('entrevista_id', new.id)),
      (new.adoptante_id, 'push',  'entrevista_cancelada', 'Entrevista cancelada',
       format('Tu entrevista de %s fue cancelada: %s', v_mascota, new.motivo_cancelacion),
       jsonb_build_object('entrevista_id', new.id));
  end if;

  return null;
end;
$$;

create trigger entrevistas_despues
  after insert or update on public.entrevistas
  for each row execute function public.trg_entrevistas_despues();

-- =====================================================================
-- 9. Donaciones: elegibilidad del refugio (RN-02, 13, 14), transiciones (RN-07)
-- =====================================================================
create or replace function public.trg_donaciones_antes()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_ref record;
begin
  if tg_op = 'INSERT' then
    select estado, stripe_estado into v_ref from public.refugios where id = new.refugio_id;
    if v_ref.estado <> 'activo' or v_ref.stripe_estado <> 'vinculada' then
      raise exception 'El refugio no puede recibir donaciones (debe estar Activo y con Stripe vinculada).' using errcode = '23514';
    end if;

    if new.tipo = 'post_adopcion' then
      if not exists (
        select 1 from public.adopciones
        where id = new.adopcion_id and adoptante_id = new.donante_id and refugio_id = new.refugio_id
      ) then
        raise exception 'La donación post-adopción solo aplica al refugio donde adoptaste (RN-14).' using errcode = '23514';
      end if;
    end if;

    return new;
  end if;

  if new.estado is distinct from old.estado then
    if not (old.estado = 'pendiente' and new.estado in ('exitosa', 'fallida')) then
      raise exception 'Transición de donación no permitida: % -> % (RN-07).', old.estado, new.estado using errcode = '23514';
    end if;
    if new.estado = 'exitosa' then
      new.confirmada_en := coalesce(new.confirmada_en, now());
    end if;
  end if;

  return new;
end;
$$;

create trigger donaciones_antes
  before insert or update on public.donaciones
  for each row execute function public.trg_donaciones_antes();

create or replace function public.trg_donaciones_despues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ref record;
begin
  if tg_op = 'INSERT' then
    perform public.registrar_bitacora('donacion', new.id, null, new.estado::text, null, new.donante_id);
  elsif new.estado is distinct from old.estado then
    perform public.registrar_bitacora('donacion', new.id, old.estado::text, new.estado::text, new.motivo_fallo, null);

    if new.estado = 'exitosa' then
      select nombre, responsable_id into v_ref from public.refugios where id = new.refugio_id;

      -- RF-58: confirmar al donante
      insert into public.notificaciones (usuario_id, canal, tipo, titulo, cuerpo, datos, dedupe_key)
      values
        (new.donante_id, 'panel', 'donacion_confirmada', 'Donación confirmada',
         format('¡Gracias! Tu donación de $%s MXN a %s fue confirmada.', new.monto, v_ref.nombre),
         jsonb_build_object('donacion_id', new.id), 'don_conf_p:' || new.id),
        (new.donante_id, 'push',  'donacion_confirmada', 'Donación confirmada',
         format('¡Gracias! Tu donación de $%s MXN a %s fue confirmada.', new.monto, v_ref.nombre),
         jsonb_build_object('donacion_id', new.id), 'don_conf_push:' || new.id),
        -- RF-59: avisar al Admin de Refugio
        (v_ref.responsable_id, 'panel', 'donacion_recibida', 'Nueva donación recibida',
         format('Recibiste una donación de $%s MXN.', new.monto),
         jsonb_build_object('donacion_id', new.id), 'don_rec_p:' || new.id)
      on conflict (dedupe_key) do nothing;
    end if;
  end if;

  return null;
end;
$$;

create trigger donaciones_despues
  after insert or update on public.donaciones
  for each row execute function public.trg_donaciones_despues();
