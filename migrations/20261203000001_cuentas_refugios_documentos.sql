-- =====================================================================
-- PetMatch · Migración 001 · Cuentas, refugios y documentos
-- SRS: RF-01, 04, 07, 08-19, 47-48 · RN-01, 02, 03, 17, 18 · RNF-07, 12
-- Las tablas nacen con RLS activo y SIN políticas: nadie accede hasta que
-- la migración 006 defina los permisos por rol (seguro por omisión).
-- =====================================================================

-- ---------- Tipos (catálogos cerrados, RN-18) ----------
create type public.rol_usuario as enum (
  'super_admin',      -- aprueba/suspende refugios (RN-03)
  'admin_refugio',    -- responsable de un refugio aprobado
  'representante',    -- envió solicitud de registro, aún sin aprobar
  'adoptante'         -- usuario de la app móvil
);

create type public.estado_refugio as enum (
  'correo_por_confirmar',
  'pendiente_verificacion',
  'informacion_adicional_requerida',
  'activo',
  'rechazado',
  'suspendido'
);

create type public.estado_stripe as enum ('sin_vincular', 'en_proceso', 'vinculada');

create type public.tipo_documento_refugio as enum (
  'identificacion',          -- identificación oficial del responsable
  'comprobante_domicilio',   -- comprobante de domicilio del refugio
  'constancia_existencia',   -- acta, constancia o carta de la organización
  'foto'                     -- fotos del refugio (mínimo 3)
);

-- ---------- Utilidad: actualizar "actualizado_en" ----------
create or replace function public.set_actualizado_en()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.actualizado_en := now();
  return new;
end;
$$;

-- =====================================================================
-- perfiles: una fila por cuenta de auth.users (el correo vive en Auth)
-- =====================================================================
create table public.perfiles (
  id                 uuid primary key references auth.users (id) on delete cascade,
  nombre             text not null check (length(btrim(nombre)) > 0),
  rol                public.rol_usuario not null default 'adoptante',
  stripe_customer_id text unique,   -- RN-09: solo el identificador, nunca datos de pago
  creado_en          timestamptz not null default now(),
  actualizado_en     timestamptz not null default now()
);
comment on table public.perfiles is 'Cuenta de persona. El correo y la contraseña están en auth.users.';
comment on column public.perfiles.stripe_customer_id is 'Cliente de Stripe del donante. No se guardan tarjetas ni métodos de pago (RNF-10).';

create trigger perfiles_actualizado_en
  before update on public.perfiles
  for each row execute function public.set_actualizado_en();

-- El rol NUNCA lo decide el cliente (RN-03): solo se toma de app_metadata,
-- que únicamente puede escribir el servidor (API con clave de servicio).
create or replace function public.crear_perfil_para_usuario()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_rol public.rol_usuario;
begin
  v_rol := case new.raw_app_meta_data ->> 'rol'
             when 'representante' then 'representante'::public.rol_usuario
             else 'adoptante'::public.rol_usuario
           end;

  insert into public.perfiles (id, nombre, rol)
  values (
    new.id,
    coalesce(nullif(btrim(new.raw_user_meta_data ->> 'nombre'), ''), 'Sin nombre'),
    v_rol
  );
  return new;
end;
$$;

create trigger auth_usuario_creado
  after insert on auth.users
  for each row execute function public.crear_perfil_para_usuario();

-- Un usuario con sesión normal no puede cambiar su propio rol (RF-07).
create or replace function public.bloquear_cambio_de_rol()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.rol is distinct from old.rol
     and (auth.jwt() ->> 'role') in ('authenticated', 'anon') then
    raise exception 'El rol solo puede cambiarlo el sistema.' using errcode = '42501';
  end if;
  return new;
end;
$$;

create trigger perfiles_bloquear_rol
  before update on public.perfiles
  for each row execute function public.bloquear_cambio_de_rol();

-- =====================================================================
-- refugios: el refugio y su solicitud de registro (RF-08 a RF-19)
-- =====================================================================
create table public.refugios (
  id                  uuid primary key default gen_random_uuid(),
  responsable_id      uuid not null unique                -- un solo admin por refugio (RN-03)
                        references public.perfiles (id) on delete restrict,
  nombre              text not null check (length(btrim(nombre)) > 0),
  nombre_responsable  text not null check (length(btrim(nombre_responsable)) > 0),
  correo              text not null check (length(btrim(correo)) > 0),
  telefono            text not null check (length(btrim(telefono)) > 0),
  ciudad              text not null check (length(btrim(ciudad)) > 0),
  direccion           text not null check (length(btrim(direccion)) > 0),
  descripcion         text not null check (length(btrim(descripcion)) > 0),

  estado              public.estado_refugio not null default 'correo_por_confirmar',
  motivo_estado       text,                                -- lo que ve el afectado (RN-17)

  stripe_account_id   text unique,                         -- se BORRA al desvincular (RF-48, RN-09)
  stripe_estado       public.estado_stripe not null default 'sin_vincular',

  enviada_en          timestamptz,                         -- pasó a "pendiente de verificación"
  resuelta_en         timestamptz,                         -- aprobada o rechazada
  creado_en           timestamptz not null default now(),
  actualizado_en      timestamptz not null default now(),

  -- RN-17: rechazar, suspender y pedir información exigen motivo.
  constraint refugios_motivo_obligatorio check (
    estado not in ('rechazado', 'suspendido', 'informacion_adicional_requerida')
    or length(btrim(coalesce(motivo_estado, ''))) > 0
  ),
  -- RF-47/48: hay identificador de Stripe si y solo si la cuenta no está "sin vincular".
  constraint refugios_stripe_coherente check (
    (stripe_estado = 'sin_vincular') = (stripe_account_id is null)
  )
);
comment on table public.refugios is 'Refugio y su solicitud de registro. Estados y transiciones: RN-01.';

create index refugios_estado_idx on public.refugios (estado);

create trigger refugios_actualizado_en
  before update on public.refugios
  for each row execute function public.set_actualizado_en();

-- =====================================================================
-- documentos_refugio: documentos y fotos de la solicitud (RF-09, RNF-12)
-- =====================================================================
create table public.documentos_refugio (
  id             uuid primary key default gen_random_uuid(),
  refugio_id     uuid not null references public.refugios (id) on delete cascade,
  tipo           public.tipo_documento_refugio not null,
  storage_path   text not null unique,
  nombre_archivo text not null,
  mime_type      text not null check (mime_type in ('application/pdf', 'image/jpeg', 'image/png')),
  tamano_bytes   integer not null check (tamano_bytes > 0 and tamano_bytes <= 5 * 1024 * 1024), -- 5 MB
  subido_en      timestamptz not null default now(),
  constraint documentos_foto_es_imagen check (tipo <> 'foto' or mime_type like 'image/%')
);
create index documentos_refugio_refugio_idx on public.documentos_refugio (refugio_id);

-- ¿La solicitud trae los 3 documentos obligatorios y al menos 3 fotos? (RF-09, RN-18)
create or replace function public.refugio_documentacion_completa(p_refugio uuid)
returns boolean
language sql
stable
set search_path = ''
as $$
  select
    count(*) filter (where tipo = 'identificacion')        >= 1 and
    count(*) filter (where tipo = 'comprobante_domicilio') >= 1 and
    count(*) filter (where tipo = 'constancia_existencia') >= 1 and
    count(*) filter (where tipo = 'foto')                  >= 3
  from public.documentos_refugio
  where refugio_id = p_refugio;
$$;

-- ---------- Seguridad por omisión (RNF-07) ----------
alter table public.perfiles           enable row level security;
alter table public.refugios           enable row level security;
alter table public.documentos_refugio enable row level security;
