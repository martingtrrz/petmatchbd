-- =====================================================================
-- PetMatch · Migración 008 · Endurecimiento de seguridad (auditoría SRS)
-- SRS: RF-07, 16, 32, 61 · RNF-13 (OWASP/ASVS/MASVS), RNF-31
-- =====================================================================

-- 1. Revocar ejecución directa de registrar_bitacora a clientes (RNF-31, RNF-13)
--    Solo los triggers internos deben escribir en bitácora.
revoke all on function public.registrar_bitacora(
  public.entidad_bitacora, uuid, text, text, text, uuid
) from public, anon, authenticated;

-- 2. Restringir RPCs de adoptante únicamente a usuarios autenticados
revoke all on function public.buscar_mascotas_compatibles(
  uuid, public.especie_mascota, public.tamano_mascota, public.rango_edad, public.sexo_mascota, public.nivel_actividad
) from public, anon;
grant execute on function public.buscar_mascotas_compatibles(
  uuid, public.especie_mascota, public.tamano_mascota, public.rango_edad, public.sexo_mascota, public.nivel_actividad
) to authenticated;

-- 3. Impedir que el representante modifique datos del refugio mientras está
--    en revisión, rechazado o suspendido (RF-12, RF-15, RF-16, RF-17).
create or replace function public.trg_refugios_bloquear_edicion_fuera_de_turno()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(auth.jwt() ->> 'role', '') in ('authenticated', 'anon')
     and public.mi_rol() <> 'super_admin'
     and old.estado in ('pendiente_verificacion', 'rechazado', 'suspendido') then
    raise exception 'No puedes editar los datos del refugio en el estado actual (%).', old.estado using errcode = '42501';
  end if;
  return new;
end;
$$;

create trigger refugios_bloquear_edicion
  before update on public.refugios
  for each row execute function public.trg_refugios_bloquear_edicion_fuera_de_turno();

-- 4. Proteger columnas inmutables en solicitudes_adopcion (RF-32, RF-36)
create or replace function public.trg_solicitudes_proteger_campos()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(auth.jwt() ->> 'role', '') in ('authenticated', 'anon') then
    if new.mascota_id          is distinct from old.mascota_id
       or new.adoptante_id     is distinct from old.adoptante_id
       or new.refugio_id       is distinct from old.refugio_id
       or new.motivo_adopcion  is distinct from old.motivo_adopcion
       or new.tipo_vivienda    is distinct from old.tipo_vivienda
       or new.personas_hogar   is distinct from old.personas_hogar
       or new.direccion_domicilio is distinct from old.direccion_domicilio
       or new.acepta_seguimiento  is distinct from old.acepta_seguimiento
       or new.perfil_snapshot  is distinct from old.perfil_snapshot then
      raise exception 'No se pueden modificar los datos enviados por el adoptante.' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

create trigger solicitudes_proteger_campos
  before update on public.solicitudes_adopcion
  for each row execute function public.trg_solicitudes_proteger_campos();

-- 5. Proteger columnas inmutables en entrevistas
create or replace function public.trg_entrevistas_proteger_campos()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(auth.jwt() ->> 'role', '') in ('authenticated', 'anon') then
    if new.tipo                is distinct from old.tipo
       or new.solicitud_id     is distinct from old.solicitud_id
       or new.hito_id          is distinct from old.hito_id
       or new.refugio_id       is distinct from old.refugio_id
       or new.adoptante_id     is distinct from old.adoptante_id
       or new.direccion_domicilio is distinct from old.direccion_domicilio
       or new.agendada_por     is distinct from old.agendada_por then
      raise exception 'No se pueden cambiar los vínculos ni el domicilio de la entrevista.' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

create trigger entrevistas_proteger_campos
  before update on public.entrevistas
  for each row execute function public.trg_entrevistas_proteger_campos();

-- 6. En notificaciones, un cliente solo puede actualizar leida_en
create or replace function public.trg_notificaciones_solo_leida()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(auth.jwt() ->> 'role', '') in ('authenticated', 'anon') then
    if new.usuario_id       is distinct from old.usuario_id
       or new.canal         is distinct from old.canal
       or new.tipo          is distinct from old.tipo
       or new.titulo        is distinct from old.titulo
       or new.cuerpo        is distinct from old.cuerpo
       or new.datos         is distinct from old.datos
       or new.programada_para is distinct from old.programada_para
       or new.enviada_en    is distinct from old.enviada_en
       or new.cancelada_en  is distinct from old.cancelada_en
       or new.dedupe_key    is distinct from old.dedupe_key then
      raise exception 'Solo puedes marcar la notificación como leída.' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

create trigger notificaciones_solo_leida
  before update on public.notificaciones
  for each row execute function public.trg_notificaciones_solo_leida();
