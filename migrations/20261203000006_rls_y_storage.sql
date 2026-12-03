-- =====================================================================
-- PetMatch · Migración 006 · Políticas RLS por rol y Storage
-- SRS: RF-07, 10, 13, 17, 19, 25, 34-36, 46, 55-61 · RN-01, 02, 16
--      RNF-07, 12, 13, 31
-- =====================================================================

-- =====================================================================
-- 1. Funciones auxiliares de rol (SECURITY DEFINER: evitan recursión RLS)
-- =====================================================================
create or replace function public.mi_rol()
returns public.rol_usuario
language sql
stable
security definer
set search_path = ''
as $$
  select rol from public.perfiles where id = auth.uid();
$$;

create or replace function public.es_super_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.perfiles where id = auth.uid() and rol = 'super_admin'
  );
$$;

create or replace function public.mi_refugio_id()
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select id from public.refugios where responsable_id = auth.uid() limit 1;
$$;

create or replace function public.es_admin_refugio_activo(p_refugio_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.refugios r
    join public.perfiles p on p.id = r.responsable_id
    where r.id = p_refugio_id
      and r.responsable_id = auth.uid()
      and r.estado = 'activo'
      and p.rol = 'admin_refugio'
  );
$$;

-- =====================================================================
-- 2. Candados de rol en columnas sensibles (RF-07, RN-01, RN-09)
-- =====================================================================
create or replace function public.trg_refugios_permiso_cambio()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_rol_jwt text := coalesce(auth.jwt() ->> 'role', '');
  v_rol_usr public.rol_usuario;
begin
  -- El servidor (service_role / postgres) no tiene restricción de JWT de cliente
  if v_rol_jwt not in ('authenticated', 'anon') then
    return new;
  end if;

  v_rol_usr := public.mi_rol();

  -- Ningún cliente puede tocar los campos de Stripe directamente (R-07, RN-09)
  if new.stripe_account_id is distinct from old.stripe_account_id
     or new.stripe_estado is distinct from old.stripe_estado then
    raise exception 'La cuenta de Stripe solo se gestiona desde el servidor.' using errcode = '42501';
  end if;

  -- Cambios de estado: solo Super Admin, excepto reenvío de info adicional por el representante
  if new.estado is distinct from old.estado then
    if v_rol_usr = 'super_admin' then
      if not (
        (old.estado = 'pendiente_verificacion' and new.estado in ('activo', 'rechazado', 'informacion_adicional_requerida')) or
        (old.estado = 'activo'                 and new.estado = 'suspendido') or
        (old.estado = 'suspendido'             and new.estado = 'activo')
      ) then
        raise exception 'El Super Admin no puede aplicar esa transición (% -> %).', old.estado, new.estado using errcode = '42501';
      end if;
    elsif v_rol_usr = 'representante'
          and old.estado = 'informacion_adicional_requerida'
          and new.estado = 'pendiente_verificacion' then
      null; -- permitido (RF-16)
    else
      raise exception 'No tienes permiso para cambiar el estado del refugio (RN-01).' using errcode = '42501';
    end if;
  end if;

  return new;
end;
$$;

create trigger refugios_permiso_cambio
  before update on public.refugios
  for each row execute function public.trg_refugios_permiso_cambio();

-- Un adoptante no puede alterar la fecha programada ni los días de un hito, ni el stripe_customer_id
create or replace function public.trg_perfiles_proteger_stripe()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.stripe_customer_id is distinct from old.stripe_customer_id
     and coalesce(auth.jwt() ->> 'role', '') in ('authenticated', 'anon') then
    raise exception 'El identificador de cliente de Stripe solo lo asigna el servidor.' using errcode = '42501';
  end if;
  return new;
end;
$$;

create trigger perfiles_proteger_stripe
  before update on public.perfiles
  for each row execute function public.trg_perfiles_proteger_stripe();

create or replace function public.trg_hitos_proteger_campos()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(auth.jwt() ->> 'role', '') in ('authenticated', 'anon') then
    if new.adopcion_id is distinct from old.adopcion_id
       or new.dias is distinct from old.dias
       or new.fecha_programada is distinct from old.fecha_programada
       or new.alerta_vencido_generada_en is distinct from old.alerta_vencido_generada_en then
      raise exception 'No puedes modificar la programación del hito.' using errcode = '42501';
    end if;
    if new.estado not in ('completado', 'completado_con_retraso') then
      raise exception 'El adoptante solo puede completar un hito.' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

create trigger hitos_proteger_campos
  before update on public.hitos
  for each row execute function public.trg_hitos_proteger_campos();

-- =====================================================================
-- 3. Políticas RLS por tabla (RF-07, RN-16, RNF-07, RNF-12, RNF-31)
-- =====================================================================

-- ---------- perfiles ----------
create policy perfiles_select_propio
  on public.perfiles for select to authenticated
  using (id = auth.uid());

create policy perfiles_select_super_admin
  on public.perfiles for select to authenticated
  using (public.es_super_admin());

-- RN-16: Admin de Refugio solo ve datos personales de adoptantes con solicitud en su refugio
create policy perfiles_select_solicitantes_refugio
  on public.perfiles for select to authenticated
  using (
    public.mi_rol() = 'admin_refugio'
    and exists (
      select 1 from public.solicitudes_adopcion s
      where s.adoptante_id = perfiles.id
        and s.refugio_id = public.mi_refugio_id()
    )
  );

create policy perfiles_update_propio
  on public.perfiles for update to authenticated
  using (id = auth.uid())
  with check (id = auth.uid());

-- ---------- refugios ----------
create policy refugios_select_super_admin
  on public.refugios for select to authenticated
  using (public.es_super_admin());

create policy refugios_select_propio
  on public.refugios for select to authenticated
  using (responsable_id = auth.uid());

create policy refugios_select_adoptante
  on public.refugios for select to authenticated
  using (
    public.mi_rol() = 'adoptante'
    and (
      estado = 'activo'
      or exists (select 1 from public.solicitudes_adopcion s where s.refugio_id = refugios.id and s.adoptante_id = auth.uid())
      or exists (select 1 from public.donaciones d where d.refugio_id = refugios.id and d.donante_id = auth.uid())
    )
  );

create policy refugios_insert_representante
  on public.refugios for insert to authenticated
  with check (
    public.mi_rol() = 'representante'
    and responsable_id = auth.uid()
    and estado = 'correo_por_confirmar'
    and stripe_estado = 'sin_vincular'
    and stripe_account_id is null
  );

create policy refugios_update_super_admin
  on public.refugios for update to authenticated
  using (public.es_super_admin())
  with check (public.es_super_admin());

create policy refugios_update_responsable
  on public.refugios for update to authenticated
  using (responsable_id = auth.uid())
  with check (responsable_id = auth.uid());

-- ---------- documentos_refugio (RNF-12, RN-16) ----------
create policy docs_select_super_y_propio
  on public.documentos_refugio for select to authenticated
  using (
    public.es_super_admin()
    or refugio_id = public.mi_refugio_id()
  );

create policy docs_insert_propio_editable
  on public.documentos_refugio for insert to authenticated
  with check (
    exists (
      select 1 from public.refugios r
      where r.id = refugio_id
        and r.responsable_id = auth.uid()
        and r.estado in ('correo_por_confirmar', 'informacion_adicional_requerida')
    )
  );

create policy docs_delete_propio_editable
  on public.documentos_refugio for delete to authenticated
  using (
    exists (
      select 1 from public.refugios r
      where r.id = refugio_id
        and r.responsable_id = auth.uid()
        and r.estado in ('correo_por_confirmar', 'informacion_adicional_requerida')
    )
  );

-- ---------- perfiles_compatibilidad (RF-28) ----------
create policy compat_propio_all
  on public.perfiles_compatibilidad for all to authenticated
  using (adoptante_id = auth.uid() and public.mi_rol() = 'adoptante')
  with check (adoptante_id = auth.uid() and public.mi_rol() = 'adoptante');

-- ---------- mascotas y mascota_fotos (RF-20..25, RN-02) ----------
create policy mascotas_select_super_admin
  on public.mascotas for select to authenticated
  using (public.es_super_admin());

create policy mascotas_select_admin_propio
  on public.mascotas for select to authenticated
  using (refugio_id = public.mi_refugio_id());

create policy mascotas_select_adoptante
  on public.mascotas for select to authenticated
  using (
    public.mi_rol() = 'adoptante'
    and (
      (
        eliminada_en is null
        and estado = 'disponible'
        and exists (select 1 from public.refugios r where r.id = mascotas.refugio_id and r.estado = 'activo')
      )
      or exists (select 1 from public.solicitudes_adopcion s where s.mascota_id = mascotas.id and s.adoptante_id = auth.uid())
      or exists (select 1 from public.adopciones a where a.mascota_id = mascotas.id and a.adoptante_id = auth.uid())
    )
  );

create policy mascotas_insert_admin_activo
  on public.mascotas for insert to authenticated
  with check (public.es_admin_refugio_activo(refugio_id));

create policy mascotas_update_admin_activo
  on public.mascotas for update to authenticated
  using (public.es_admin_refugio_activo(refugio_id))
  with check (public.es_admin_refugio_activo(refugio_id));

create policy mascota_fotos_select_visibles
  on public.mascota_fotos for select to authenticated
  using (exists (select 1 from public.mascotas m where m.id = mascota_id));

create policy mascota_fotos_insert_admin
  on public.mascota_fotos for insert to authenticated
  with check (
    exists (
      select 1 from public.mascotas m
      where m.id = mascota_id and public.es_admin_refugio_activo(m.refugio_id)
    )
  );

create policy mascota_fotos_delete_admin
  on public.mascota_fotos for delete to authenticated
  using (
    exists (
      select 1 from public.mascotas m
      where m.id = mascota_id and public.es_admin_refugio_activo(m.refugio_id)
    )
  );

-- ---------- solicitudes_adopcion (RF-07, RF-32..37, RF-40) ----------
create policy solicitudes_select_adoptante
  on public.solicitudes_adopcion for select to authenticated
  using (adoptante_id = auth.uid());

create policy solicitudes_select_refugio
  on public.solicitudes_adopcion for select to authenticated
  using (refugio_id = public.mi_refugio_id());

create policy solicitudes_insert_adoptante
  on public.solicitudes_adopcion for insert to authenticated
  with check (
    public.mi_rol() = 'adoptante'
    and adoptante_id = auth.uid()
    and estado = 'pendiente'
  );

create policy solicitudes_update_refugio
  on public.solicitudes_adopcion for update to authenticated
  using (public.es_admin_refugio_activo(refugio_id))
  with check (public.es_admin_refugio_activo(refugio_id));

-- ---------- contratos (RF-38) ----------
create policy contratos_select_partes
  on public.contratos for select to authenticated
  using (adoptante_id = auth.uid() or refugio_id = public.mi_refugio_id());

create policy contratos_insert_refugio
  on public.contratos for insert to authenticated
  with check (
    public.es_admin_refugio_activo(refugio_id)
    and generado_por = auth.uid()
  );

-- ---------- adopciones (RF-39) ----------
create policy adopciones_select_partes
  on public.adopciones for select to authenticated
  using (adoptante_id = auth.uid() or refugio_id = public.mi_refugio_id());

create policy adopciones_insert_refugio
  on public.adopciones for insert to authenticated
  with check (
    public.es_admin_refugio_activo(refugio_id)
    and registrada_por = auth.uid()
  );

-- ---------- hitos (RF-43..46) ----------
create policy hitos_select_partes
  on public.hitos for select to authenticated
  using (
    exists (
      select 1 from public.adopciones a
      where a.id = adopcion_id
        and (a.adoptante_id = auth.uid() or a.refugio_id = public.mi_refugio_id())
    )
  );

create policy hitos_update_adoptante
  on public.hitos for update to authenticated
  using (
    exists (
      select 1 from public.adopciones a
      where a.id = adopcion_id and a.adoptante_id = auth.uid()
    )
  )
  with check (
    exists (
      select 1 from public.adopciones a
      where a.id = adopcion_id and a.adoptante_id = auth.uid()
    )
  );

-- ---------- entrevistas (cambio acordado) ----------
create policy entrevistas_select_adoptante
  on public.entrevistas for select to authenticated
  using (adoptante_id = auth.uid());

create policy entrevistas_select_refugio
  on public.entrevistas for select to authenticated
  using (refugio_id = public.mi_refugio_id());

create policy entrevistas_select_super_admin
  on public.entrevistas for select to authenticated
  using (public.es_super_admin());

create policy entrevistas_insert_refugio
  on public.entrevistas for insert to authenticated
  with check (
    public.es_admin_refugio_activo(refugio_id)
    and agendada_por = auth.uid()
  );

create policy entrevistas_update_refugio
  on public.entrevistas for update to authenticated
  using (public.es_admin_refugio_activo(refugio_id))
  with check (public.es_admin_refugio_activo(refugio_id));

-- ---------- apadrinamientos y donaciones (RF-19, 50, 55, 56; RN-07) ----------
-- Nota: INSERT/UPDATE solo los realiza el backend (service_role) tras validar con Stripe.
create policy apadrinamientos_select_visibles
  on public.apadrinamientos for select to authenticated
  using (
    donante_id = auth.uid()
    or refugio_id = public.mi_refugio_id()
    or public.es_super_admin()
  );

create policy donaciones_select_visibles
  on public.donaciones for select to authenticated
  using (
    donante_id = auth.uid()
    or refugio_id = public.mi_refugio_id()
    or public.es_super_admin()
  );

-- ---------- dispositivos_push y notificaciones ----------
create policy dispositivos_propios_all
  on public.dispositivos_push for all to authenticated
  using (usuario_id = auth.uid())
  with check (usuario_id = auth.uid());

create policy notificaciones_select_panel
  on public.notificaciones for select to authenticated
  using (usuario_id = auth.uid() and canal = 'panel' and cancelada_en is null);

create policy notificaciones_update_leida
  on public.notificaciones for update to authenticated
  using (usuario_id = auth.uid() and canal = 'panel')
  with check (usuario_id = auth.uid() and canal = 'panel');

-- ---------- bitacora (RF-61, RNF-31) ----------
create policy bitacora_select_super_admin
  on public.bitacora for select to authenticated
  using (public.es_super_admin());

-- =====================================================================
-- 4. Storage: buckets y políticas (RNF-05, RNF-12)
-- =====================================================================
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('mascota-fotos',      'mascota-fotos',      true,  5 * 1024 * 1024, array['image/jpeg', 'image/png']),
  ('refugio-documentos', 'refugio-documentos', false, 5 * 1024 * 1024, array['application/pdf', 'image/jpeg', 'image/png']),
  ('hito-fotos',         'hito-fotos',         false, 1 * 1024 * 1024, array['image/jpeg', 'image/png'])
on conflict (id) do update set
  public             = excluded.public,
  file_size_limit    = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- mascota-fotos: lectura pública (RNF-12); escritura solo por su refugio activo
-- Ruta esperada: {refugio_id}/{mascota_id}/{archivo}
create policy storage_mascota_fotos_select
  on storage.objects for select
  using (bucket_id = 'mascota-fotos');

create policy storage_mascota_fotos_insert
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'mascota-fotos'
    and (storage.foldername(name))[1] = public.mi_refugio_id()::text
    and public.es_admin_refugio_activo(public.mi_refugio_id())
  );

create policy storage_mascota_fotos_delete
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'mascota-fotos'
    and (storage.foldername(name))[1] = public.mi_refugio_id()::text
    and public.es_admin_refugio_activo(public.mi_refugio_id())
  );

-- refugio-documentos: solo Super Admin y el propio refugio (RNF-12)
-- Ruta esperada: {refugio_id}/{archivo}
create policy storage_refugio_docs_select
  on storage.objects for select to authenticated
  using (
    bucket_id = 'refugio-documentos'
    and (
      public.es_super_admin()
      or (storage.foldername(name))[1] = public.mi_refugio_id()::text
    )
  );

create policy storage_refugio_docs_insert
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'refugio-documentos'
    and (storage.foldername(name))[1] = public.mi_refugio_id()::text
    and exists (
      select 1 from public.refugios r
      where r.id = public.mi_refugio_id()
        and r.estado in ('correo_por_confirmar', 'informacion_adicional_requerida')
    )
  );

create policy storage_refugio_docs_delete
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'refugio-documentos'
    and (storage.foldername(name))[1] = public.mi_refugio_id()::text
    and exists (
      select 1 from public.refugios r
      where r.id = public.mi_refugio_id()
        and r.estado in ('correo_por_confirmar', 'informacion_adicional_requerida')
    )
  );

-- hito-fotos: solo el adoptante de esa adopción y su refugio (RF-43, RF-46)
-- Ruta esperada: {adopcion_id}/{archivo}
create policy storage_hito_fotos_select
  on storage.objects for select to authenticated
  using (
    bucket_id = 'hito-fotos'
    and exists (
      select 1 from public.adopciones a
      where a.id::text = (storage.foldername(name))[1]
        and (a.adoptante_id = auth.uid() or a.refugio_id = public.mi_refugio_id())
    )
  );

create policy storage_hito_fotos_insert
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'hito-fotos'
    and exists (
      select 1 from public.adopciones a
      where a.id::text = (storage.foldername(name))[1]
        and a.adoptante_id = auth.uid()
    )
  );
