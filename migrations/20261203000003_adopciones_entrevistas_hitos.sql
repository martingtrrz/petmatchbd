-- =====================================================================
-- PetMatch · Migración 003 · Solicitudes, entrevistas, contratos, entregas e hitos
-- SRS: RF-32 a RF-46 · RN-06, 10, 12, 15, 17 · RNF-05, 07, 24
--      + cambio acordado de entrevistas a domicilio (adopción y por hito)
-- =====================================================================

-- ---------- Tipos ----------
create type public.estado_solicitud as enum (
  'pendiente',
  'aprobada',
  'rechazada',
  'cancelada'
);

create type public.tipo_entrevista as enum ('adopcion', 'hito');

create type public.estado_entrevista as enum (
  'programada',
  'realizada',
  'cancelada'   -- si el adoptante no asiste, se cancela indicando ese motivo (RN-17)
);

create type public.estado_hito as enum (
  'pendiente',
  'disponible',
  'completado',
  'vencido',
  'completado_con_retraso'
);

create type public.nivel_hito as enum ('excelente', 'buena', 'regular', 'mala');

-- =====================================================================
-- solicitudes_adopcion: petición del adoptante (RF-32 a RF-37, RF-40)
-- =====================================================================
create table public.solicitudes_adopcion (
  id                  uuid primary key default gen_random_uuid(),
  mascota_id          uuid not null references public.mascotas (id) on delete restrict,
  adoptante_id        uuid not null references public.perfiles (id) on delete restrict,
  refugio_id          uuid not null references public.refugios (id) on delete restrict,

  -- Formulario de RF-32 + domicilio obligatorio desde el inicio
  motivo_adopcion     text not null check (length(btrim(motivo_adopcion)) > 0),
  tipo_vivienda       text not null check (length(btrim(tipo_vivienda)) > 0),
  personas_hogar      smallint not null check (personas_hogar >= 1),
  direccion_domicilio text not null check (length(btrim(direccion_domicilio)) > 0),
  acepta_seguimiento  boolean not null check (acepta_seguimiento = true),
  perfil_snapshot     jsonb not null, -- copia del perfil de compatibilidad al enviar (RF-32)

  -- Estado y decisión (RN-06, RN-17)
  estado              public.estado_solicitud not null default 'pendiente',
  motivo_decision     text,
  resuelta_en         timestamptz,
  resuelta_por        uuid references public.perfiles (id) on delete set null,
  creado_en           timestamptz not null default now(),
  actualizado_en      timestamptz not null default now(),

  constraint solicitudes_motivo_obligatorio check (
    estado not in ('rechazada', 'cancelada')
    or length(btrim(coalesce(motivo_decision, ''))) > 0
  ),
  constraint solicitudes_snapshot_valido check (
    perfil_snapshot ?& array[
      'espacio', 'horas_en_casa', 'experiencia', 'compromiso', 'hay_ninos', 'tiene_otras_mascotas'
    ]
  )
);
comment on table public.solicitudes_adopcion is 'Solicitudes de adopción con copia del perfil de compatibilidad y domicilio.';

-- RN-10: un adoptante no puede tener dos solicitudes pendientes para la misma mascota.
create unique index solicitudes_pendiente_unica_idx
  on public.solicitudes_adopcion (mascota_id, adoptante_id)
  where estado = 'pendiente';

-- Una mascota solo puede tener una solicitud aprobada a la vez.
create unique index solicitudes_aprobada_unica_idx
  on public.solicitudes_adopcion (mascota_id)
  where estado = 'aprobada';

create index solicitudes_refugio_estado_idx on public.solicitudes_adopcion (refugio_id, estado, creado_en desc);
create index solicitudes_adoptante_idx      on public.solicitudes_adopcion (adoptante_id, creado_en desc);

create trigger solicitudes_actualizado_en
  before update on public.solicitudes_adopcion
  for each row execute function public.set_actualizado_en();

-- =====================================================================
-- contratos: registro digital sin validez legal (RF-38, RN-15)
-- =====================================================================
create table public.contratos (
  id             uuid primary key default gen_random_uuid(),
  solicitud_id   uuid not null unique references public.solicitudes_adopcion (id) on delete restrict,
  refugio_id     uuid not null references public.refugios (id) on delete restrict,
  mascota_id     uuid not null references public.mascotas (id) on delete restrict,
  adoptante_id   uuid not null references public.perfiles (id) on delete restrict,
  fecha_contrato date not null default ((now() at time zone 'America/Hermosillo')::date),
  condiciones    text not null check (length(btrim(condiciones)) > 0),
  datos_snapshot jsonb not null, -- datos de adoptante, mascota y refugio al momento de generar
  generado_por   uuid not null references public.perfiles (id) on delete restrict,
  creado_en      timestamptz not null default now()
);
comment on table public.contratos is 'Registro digital de contrato de adopción (sin validez legal ni firma, RN-15).';

-- =====================================================================
-- adopciones: registro de la entrega de la mascota (RF-39, RN-04)
-- =====================================================================
create table public.adopciones (
  id             uuid primary key default gen_random_uuid(),
  solicitud_id   uuid not null unique references public.solicitudes_adopcion (id) on delete restrict,
  mascota_id     uuid not null unique references public.mascotas (id) on delete restrict,
  refugio_id     uuid not null references public.refugios (id) on delete restrict,
  adoptante_id   uuid not null references public.perfiles (id) on delete restrict,
  fecha_entrega  date not null, -- hoy o anterior, nunca futura (RF-39)
  registrada_por uuid not null references public.perfiles (id) on delete restrict,
  creado_en      timestamptz not null default now()
);
comment on table public.adopciones is 'Entrega concretada. Dispara la generación de los 5 hitos (RF-39, RF-41).';

create index adopciones_adoptante_idx on public.adopciones (adoptante_id);
create index adopciones_refugio_idx   on public.adopciones (refugio_id);

-- RF-39: la fecha de entrega puede ser hoy o anterior, nunca futura (hora de Sonora).
create or replace function public.validar_fecha_entrega()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.fecha_entrega > (now() at time zone 'America/Hermosillo')::date then
    raise exception 'La fecha de entrega no puede ser futura (RF-39).' using errcode = '23514';
  end if;
  return new;
end;
$$;

create trigger adopciones_validar_fecha
  before insert or update of fecha_entrega on public.adopciones
  for each row execute function public.validar_fecha_entrega();

-- =====================================================================
-- hitos: cinco seguimientos fijos a los 7, 30, 90, 180 y 365 días (RF-41 a 46)
-- =====================================================================
create table public.hitos (
  id                         uuid primary key default gen_random_uuid(),
  adopcion_id                uuid not null references public.adopciones (id) on delete cascade,
  dias                       smallint not null check (dias in (7, 30, 90, 180, 365)),
  fecha_programada           date not null,
  estado                     public.estado_hito not null default 'pendiente',

  -- Formulario del adoptante (RF-43, RNF-05)
  estado_salud               public.nivel_hito,
  adaptacion                 public.nivel_hito,
  comentarios                text,
  foto_path                  text unique,
  foto_mime_type             text check (foto_mime_type is null or foto_mime_type in ('image/jpeg', 'image/png')),
  foto_tamano_bytes          integer check (foto_tamano_bytes is null or (foto_tamano_bytes > 0 and foto_tamano_bytes <= 1024 * 1024)), -- <= 1 MB

  completado_en              timestamptz,
  vencido_en                 timestamptz,
  alerta_vencido_generada_en timestamptz,
  creado_en                  timestamptz not null default now(),
  actualizado_en             timestamptz not null default now(),

  unique (adopcion_id, dias), -- RNF-24: nunca duplicar un hito

  -- RF-43: sin campos completos y foto no puede quedar completado.
  constraint hitos_completado_datos_obligatorios check (
    estado not in ('completado', 'completado_con_retraso')
    or (
      estado_salud is not null
      and adaptacion is not null
      and length(btrim(coalesce(comentarios, ''))) > 0
      and length(btrim(coalesce(foto_path, ''))) > 0
      and completado_en is not null
    )
  )
);
comment on table public.hitos is 'Cinco hitos post-adopción por entrega (RN-12).';

create index hitos_estado_fecha_idx on public.hitos (estado, fecha_programada);

create trigger hitos_actualizado_en
  before update on public.hitos
  for each row execute function public.set_actualizado_en();

-- =====================================================================
-- entrevistas: visitas a domicilio (adopción y seguimiento por hito)
-- =====================================================================
create table public.entrevistas (
  id                  uuid primary key default gen_random_uuid(),
  tipo                public.tipo_entrevista not null,
  solicitud_id        uuid not null references public.solicitudes_adopcion (id) on delete restrict,
  hito_id             uuid references public.hitos (id) on delete restrict,
  refugio_id          uuid not null references public.refugios (id) on delete restrict,
  adoptante_id        uuid not null references public.perfiles (id) on delete restrict,

  direccion_domicilio text not null check (length(btrim(direccion_domicilio)) > 0),
  fecha_hora          timestamptz not null,
  estado              public.estado_entrevista not null default 'programada',
  notas_refugio       text,
  motivo_cancelacion  text,
  agendada_por        uuid not null references public.perfiles (id) on delete restrict,

  creado_en           timestamptz not null default now(),
  actualizado_en      timestamptz not null default now(),

  constraint entrevistas_tipo_hito_coherente check (
    (tipo = 'adopcion' and hito_id is null)
    or (tipo = 'hito' and hito_id is not null)
  ),
  constraint entrevistas_motivo_cancelacion_obligatorio check (
    estado <> 'cancelada'
    or length(btrim(coalesce(motivo_cancelacion, ''))) > 0
  )
);
comment on table public.entrevistas is 'Entrevistas a domicilio: previa a decisión o por hito post-adopción.';

-- A lo más una entrevista programada por solicitud (si se cancela se puede agendar otra).
create unique index entrevistas_adopcion_programada_idx
  on public.entrevistas (solicitud_id)
  where tipo = 'adopcion' and estado = 'programada';

-- A lo más una entrevista programada o realizada por hito.
create unique index entrevistas_hito_activa_idx
  on public.entrevistas (hito_id)
  where tipo = 'hito' and estado in ('programada', 'realizada');

create index entrevistas_agenda_refugio_idx on public.entrevistas (refugio_id, fecha_hora);
create index entrevistas_adoptante_idx      on public.entrevistas (adoptante_id, estado, fecha_hora);

create trigger entrevistas_actualizado_en
  before update on public.entrevistas
  for each row execute function public.set_actualizado_en();

-- ---------- Seguridad por omisión (RNF-07) ----------
alter table public.solicitudes_adopcion enable row level security;
alter table public.contratos            enable row level security;
alter table public.adopciones           enable row level security;
alter table public.hitos                enable row level security;
alter table public.entrevistas          enable row level security;
