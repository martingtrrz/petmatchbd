-- =====================================================================
-- PetMatch · Migración 004 · Donaciones, Stripe y notificaciones
-- SRS: RF-42, 47-60 · RN-07, 09, 13, 14 · RNF-04, 07, 10, 11, 24
--      + notificaciones de entrevistas (día anterior 12:00 p. m. y 3 h antes)
-- =====================================================================

-- ---------- Tipos ----------
create type public.tipo_donacion as enum ('unica', 'mensual', 'post_adopcion');
create type public.estado_donacion as enum ('pendiente', 'exitosa', 'fallida');
create type public.estado_apadrinamiento as enum ('pendiente', 'activo', 'cancelado');

create type public.canal_notificacion as enum ('panel', 'push', 'correo');

create type public.tipo_notificacion as enum (
  'nueva_solicitud_refugio',
  'solicitud_refugio_resuelta',
  'nueva_solicitud_adopcion',
  'solicitud_adopcion_resuelta',
  'contrato_disponible',
  'recordatorio_hito',
  'hito_vencido',
  'donacion_recibida',
  'donacion_confirmada',
  'apadrinamiento_cancelado',
  'entrevista_agendada',
  'entrevista_recordatorio',
  'entrevista_cancelada'
);

-- =====================================================================
-- apadrinamientos: cargos mensuales recurrentes (RF-50, RN-09)
-- =====================================================================
create table public.apadrinamientos (
  id                     uuid primary key default gen_random_uuid(),
  donante_id             uuid not null references public.perfiles (id) on delete restrict,
  refugio_id             uuid not null references public.refugios (id) on delete restrict,
  mascota_id             uuid references public.mascotas (id) on delete restrict, -- opcional: refugio o mascota
  monto                  numeric(10, 2) not null check (monto between 20 and 10000), -- RN-13
  moneda                 char(3) not null default 'MXN' check (moneda = 'MXN'),
  estado                 public.estado_apadrinamiento not null default 'pendiente',
  stripe_subscription_id text unique, -- RN-09: solo el id de suscripción, nunca tarjetas
  cancelado_en           timestamptz,
  motivo_cancelacion     text,
  creado_en              timestamptz not null default now(),
  actualizado_en         timestamptz not null default now()
);
comment on table public.apadrinamientos is 'Apadrinamientos mensuales. El método de pago vive únicamente en Stripe (RF-50, RN-09).';

create index apadrinamientos_donante_idx on public.apadrinamientos (donante_id, estado);
create index apadrinamientos_refugio_idx on public.apadrinamientos (refugio_id, estado);

create trigger apadrinamientos_actualizado_en
  before update on public.apadrinamientos
  for each row execute function public.set_actualizado_en();

-- =====================================================================
-- donaciones: registro de pagos únicos, mensuales y post-adopción
-- =====================================================================
create table public.donaciones (
  id                       uuid primary key default gen_random_uuid(),
  donante_id               uuid not null references public.perfiles (id) on delete restrict,
  refugio_id               uuid not null references public.refugios (id) on delete restrict,
  mascota_id               uuid references public.mascotas (id) on delete restrict,
  apadrinamiento_id        uuid references public.apadrinamientos (id) on delete set null,
  adopcion_id              uuid references public.adopciones (id) on delete restrict,

  tipo                     public.tipo_donacion not null,
  monto                    numeric(10, 2) not null check (monto between 20 and 10000), -- RN-13
  moneda                   char(3) not null default 'MXN' check (moneda = 'MXN'),
  estado                   public.estado_donacion not null default 'pendiente', -- RN-07
  motivo_fallo             text,
  stripe_payment_intent_id text unique, -- RN-09: solo el id de pago

  confirmada_en            timestamptz,
  expira_en                timestamptz not null default (now() + interval '30 minutes'), -- RN-07
  creado_en                timestamptz not null default now(),
  actualizado_en           timestamptz not null default now(),

  -- RN-14 / RF-51: la donación post-adopción exige una adopción concretada.
  constraint donaciones_post_adopcion_exige_adopcion check (
    tipo <> 'post_adopcion' or adopcion_id is not null
  ),
  constraint donaciones_mensual_exige_apadrinamiento check (
    tipo <> 'mensual' or apadrinamiento_id is not null
  )
);
comment on table public.donaciones is 'Registro de donaciones. Solo el backend las marca como exitosas tras validar webhook de Stripe (RN-07).';

create index donaciones_donante_idx on public.donaciones (donante_id, estado, creado_en desc);
create index donaciones_refugio_idx on public.donaciones (refugio_id, estado, creado_en desc);
create index donaciones_expiran_idx on public.donaciones (estado, expira_en) where estado = 'pendiente';

create trigger donaciones_actualizado_en
  before update on public.donaciones
  for each row execute function public.set_actualizado_en();

-- =====================================================================
-- stripe_eventos: idempotencia de webhooks (RF-53, RNF-11)
-- =====================================================================
create table public.stripe_eventos (
  id           text primary key, -- id del evento de Stripe (evt_...)
  tipo_evento  text not null,
  payload      jsonb not null default '{}'::jsonb,
  procesado_en timestamptz not null default now()
);
comment on table public.stripe_eventos is 'Registro de eventos Stripe ya procesados para evitar duplicados (RF-53).';

-- =====================================================================
-- dispositivos_push: tokens FCM de teléfonos Android (RF-58, R-04)
-- =====================================================================
create table public.dispositivos_push (
  id             uuid primary key default gen_random_uuid(),
  usuario_id     uuid not null references public.perfiles (id) on delete cascade,
  token_fcm      text not null unique check (length(btrim(token_fcm)) > 0),
  plataforma     text not null default 'android' check (plataforma = 'android'),
  activo         boolean not null default true,
  creado_en      timestamptz not null default now(),
  actualizado_en timestamptz not null default now()
);
create index dispositivos_push_usuario_idx on public.dispositivos_push (usuario_id) where activo = true;

create trigger dispositivos_push_actualizado_en
  before update on public.dispositivos_push
  for each row execute function public.set_actualizado_en();

-- =====================================================================
-- notificaciones: avisos en panel, push FCM y correos SMTP (RF-42, 57-59)
-- =====================================================================
create table public.notificaciones (
  id              uuid primary key default gen_random_uuid(),
  usuario_id      uuid not null references public.perfiles (id) on delete cascade,
  canal           public.canal_notificacion not null,
  tipo            public.tipo_notificacion not null,
  titulo          text not null check (length(btrim(titulo)) > 0),
  cuerpo          text not null check (length(btrim(cuerpo)) > 0),
  datos           jsonb not null default '{}'::jsonb, -- ruta o ids para abrir pantalla al tocar push (RF-58)
  programada_para timestamptz not null default now(),
  enviada_en      timestamptz,
  leida_en        timestamptz,
  cancelada_en    timestamptz,
  dedupe_key      text unique, -- RNF-24: evita duplicados en tareas programadas
  creado_en       timestamptz not null default now()
);
comment on table public.notificaciones is 'Cola unificada de notificaciones en panel, push FCM y correo SMTP.';

create index notificaciones_usuario_idx
  on public.notificaciones (usuario_id, canal, creado_en desc)
  where cancelada_en is null;

create index notificaciones_pendientes_envio_idx
  on public.notificaciones (canal, programada_para)
  where enviada_en is null and cancelada_en is null;

-- ---------- Seguridad por omisión (RNF-07) ----------
alter table public.apadrinamientos   enable row level security;
alter table public.donaciones        enable row level security;
alter table public.stripe_eventos    enable row level security;
alter table public.dispositivos_push enable row level security;
alter table public.notificaciones    enable row level security;
