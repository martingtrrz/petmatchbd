-- =====================================================================
-- PetMatch · Migración 002 · Mascotas, fotos y compatibilidad
-- SRS: RF-20 a RF-31 · RN-04, 05, 18 · RNF-07, 12, 26
-- =====================================================================

-- ---------- Catálogos cerrados (RN-18) ----------
-- Nota: en PostgreSQL, los valores de un ENUM conservan el orden de
-- declaración al compararlos con <, <=, >=, >.
create type public.especie_mascota as enum ('perro', 'gato', 'otra');
create type public.tamano_mascota  as enum ('pequeno', 'mediano', 'grande');
create type public.sexo_mascota    as enum ('macho', 'hembra');
create type public.nivel_actividad as enum ('bajo', 'medio', 'alto');
create type public.rango_edad      as enum ('cachorro', 'joven', 'adulto', 'senior');

create type public.estado_mascota as enum (
  'disponible',
  'en_proceso_adopcion',
  'adoptada'
);

create type public.espacio_vivienda  as enum ('reducido', 'medio', 'amplio');
create type public.nivel_experiencia as enum ('ninguna', 'basica', 'amplia');
create type public.nivel_compromiso  as enum ('bajo', 'medio', 'alto');

-- Agrupación de edad para filtros (RN-18):
-- Cachorro (hasta 12 m), Joven (1-3 años / 13-47 m), Adulto (4-7 años / 48-95 m), Senior (8+ años / 96+ m).
create or replace function public.grupo_edad(p_meses_totales integer)
returns public.rango_edad
language sql
immutable
set search_path = ''
as $$
  select case
    when p_meses_totales <= 12 then 'cachorro'::public.rango_edad
    when p_meses_totales <  48 then 'joven'::public.rango_edad
    when p_meses_totales <  96 then 'adulto'::public.rango_edad
    else 'senior'::public.rango_edad
  end;
$$;

-- =====================================================================
-- perfiles_compatibilidad: las 6 respuestas del adoptante (RF-28, RN-05)
-- =====================================================================
create table public.perfiles_compatibilidad (
  adoptante_id         uuid primary key references public.perfiles (id) on delete cascade,
  espacio              public.espacio_vivienda  not null,
  horas_en_casa        smallint                 not null check (horas_en_casa between 0 and 24),
  experiencia          public.nivel_experiencia not null,
  compromiso           public.nivel_compromiso  not null,
  hay_ninos            boolean                  not null,
  tiene_otras_mascotas boolean                  not null,
  creado_en            timestamptz              not null default now(),
  actualizado_en       timestamptz              not null default now()
);
comment on table public.perfiles_compatibilidad is 'Las 6 respuestas del adoptante para evaluar compatibilidad (RF-28, RN-05).';

create trigger perfiles_compatibilidad_actualizado_en
  before update on public.perfiles_compatibilidad
  for each row execute function public.set_actualizado_en();

-- =====================================================================
-- mascotas: catálogo y requisitos de adopción (RF-20 a RF-24)
-- Los 6 requisitos son NOT NULL: no existe mascota disponible sin ellos (RF-24).
-- Compatibilidad con niños y con otras mascotas (RF-20 y RF-24) comparten columna.
-- =====================================================================
create table public.mascotas (
  id                       uuid primary key default gen_random_uuid(),
  refugio_id               uuid not null references public.refugios (id) on delete restrict,

  -- Datos descriptivos (RF-20)
  nombre                   text                    not null check (length(btrim(nombre)) > 0),
  especie                  public.especie_mascota  not null,
  tamano                   public.tamano_mascota   not null,
  edad_anios               smallint                not null check (edad_anios >= 0),
  edad_meses               smallint                not null check (edad_meses between 0 and 11),
  edad_total_meses         integer generated always as (edad_anios * 12 + edad_meses) stored,
  sexo                     public.sexo_mascota     not null,
  actividad                public.nivel_actividad  not null,
  descripcion              text                    not null check (length(btrim(descripcion)) > 0),

  -- Los 6 requisitos de compatibilidad (RF-24, RN-05)
  req_espacio_min          public.espacio_vivienda  not null,
  req_horas_min            smallint                 not null check (req_horas_min between 0 and 24),
  req_experiencia          public.nivel_experiencia not null,
  req_compromiso           public.nivel_compromiso  not null,
  compatible_ninos         boolean                  not null,
  compatible_otras_mascotas boolean                 not null,

  -- Estado y borrado lógico (RF-22, RF-23, RN-04)
  estado                   public.estado_mascota    not null default 'disponible',
  eliminada_en             timestamptz,
  creado_en                timestamptz              not null default now(),
  actualizado_en           timestamptz              not null default now()
);
comment on table public.mascotas is 'Mascotas publicadas por refugios activos y sus 6 requisitos de adopción (RF-20 a 24).';

create index mascotas_refugio_idx on public.mascotas (refugio_id, estado) where eliminada_en is null;
create index mascotas_busqueda_idx on public.mascotas (estado, especie, tamano, sexo, actividad) where eliminada_en is null;

create trigger mascotas_actualizado_en
  before update on public.mascotas
  for each row execute function public.set_actualizado_en();

-- =====================================================================
-- mascota_fotos: de 1 a 5 fotos JPG/PNG de máximo 5 MB (RF-20, RN-18)
-- =====================================================================
create table public.mascota_fotos (
  id           uuid primary key default gen_random_uuid(),
  mascota_id   uuid not null references public.mascotas (id) on delete cascade,
  storage_path text not null unique,
  mime_type    text not null check (mime_type in ('image/jpeg', 'image/png')),
  tamano_bytes integer not null check (tamano_bytes > 0 and tamano_bytes <= 5 * 1024 * 1024),
  orden        smallint not null check (orden between 1 and 5),
  subido_en    timestamptz not null default now(),
  unique (mascota_id, orden)
);
create index mascota_fotos_mascota_idx on public.mascota_fotos (mascota_id, orden);

-- Garantiza al menos 1 foto al cerrar la transacción (RF-20) y nunca quedar en 0 fotos (RF-21).
create or replace function public.validar_mascota_tiene_fotos()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_mascota uuid;
  v_existe  boolean;
  v_fotos   integer;
begin
  if tg_table_name = 'mascotas' then
    v_mascota := new.id;
  else
    v_mascota := old.mascota_id;
  end if;
  select exists(
    select 1 from public.mascotas where id = v_mascota and eliminada_en is null
  ) into v_existe;

  if not v_existe then
    return null;
  end if;

  select count(*) into v_fotos from public.mascota_fotos where mascota_id = v_mascota;
  if v_fotos < 1 then
    raise exception 'La mascota debe tener al menos una foto (RF-20).' using errcode = '23514';
  end if;
  return null;
end;
$$;

create constraint trigger mascotas_exigir_foto_insert
  after insert on public.mascotas
  deferrable initially deferred
  for each row execute function public.validar_mascota_tiene_fotos();

create constraint trigger mascota_fotos_exigir_minimo
  after delete on public.mascota_fotos
  deferrable initially deferred
  for each row execute function public.validar_mascota_tiene_fotos();

-- =====================================================================
-- Regla de compatibilidad en UN SOLO LUGAR (RN-05, RNF-26)
-- =====================================================================
create or replace function public.calcular_compatibilidad(
  p_espacio        public.espacio_vivienda,
  p_horas          smallint,
  p_experiencia    public.nivel_experiencia,
  p_compromiso     public.nivel_compromiso,
  p_hay_ninos      boolean,
  p_otras_mascotas boolean,
  p_req_espacio    public.espacio_vivienda,
  p_req_horas      smallint,
  p_req_exp        public.nivel_experiencia,
  p_req_comp       public.nivel_compromiso,
  p_comp_ninos     boolean,
  p_comp_mascotas  boolean
)
returns table (
  cumplidos         integer,
  espacio_cumple    boolean,
  tiempo_cumple     boolean,
  experiencia_cumple boolean,
  compromiso_cumple boolean,
  ninos_cumple      boolean,
  mascotas_cumple   boolean
)
language sql
immutable
set search_path = ''
as $$
  select
    (case when c1 then 1 else 0 end
   + case when c2 then 1 else 0 end
   + case when c3 then 1 else 0 end
   + case when c4 then 1 else 0 end
   + case when c5 then 1 else 0 end
   + case when c6 then 1 else 0 end) as cumplidos,
    c1 as espacio_cumple,
    c2 as tiempo_cumple,
    c3 as experiencia_cumple,
    c4 as compromiso_cumple,
    c5 as ninos_cumple,
    c6 as mascotas_cumple
  from (
    select
      (p_espacio     >= p_req_espacio) as c1,
      (p_horas       >= p_req_horas)   as c2,
      (p_experiencia >= p_req_exp)     as c3,
      (p_compromiso  >= p_req_comp)    as c4,
      (not p_hay_ninos      or p_comp_ninos)    as c5,
      (not p_otras_mascotas or p_comp_mascotas) as c6
  ) t;
$$;

-- Helper reutilizable por app (perfil vivo) y por panel web (perfil_snapshot jsonb).
create or replace function public.compatibilidad_desde_json(
  p_perfil  jsonb,
  p_mascota public.mascotas
)
returns table (
  cumplidos          integer,
  espacio_cumple     boolean,
  tiempo_cumple      boolean,
  experiencia_cumple boolean,
  compromiso_cumple  boolean,
  ninos_cumple       boolean,
  mascotas_cumple    boolean
)
language sql
immutable
set search_path = ''
as $$
  select * from public.calcular_compatibilidad(
    (p_perfil ->> 'espacio')::public.espacio_vivienda,
    (p_perfil ->> 'horas_en_casa')::smallint,
    (p_perfil ->> 'experiencia')::public.nivel_experiencia,
    (p_perfil ->> 'compromiso')::public.nivel_compromiso,
    (p_perfil ->> 'hay_ninos')::boolean,
    (p_perfil ->> 'tiene_otras_mascotas')::boolean,
    p_mascota.req_espacio_min,
    p_mascota.req_horas_min,
    p_mascota.req_experiencia,
    p_mascota.req_compromiso,
    p_mascota.compatible_ninos,
    p_mascota.compatible_otras_mascotas
  );
$$;

-- Búsqueda de mascotas para la app móvil (RF-25, 26, 27, 29; RN-02, 05; RNF-26).
-- Filtra exactos -> calcula los 6 criterios -> exige >= 4/6 -> ordena de mayor a menor.
create or replace function public.buscar_mascotas_compatibles(
  p_refugio_id uuid                   default null,
  p_especie    public.especie_mascota default null,
  p_tamano     public.tamano_mascota  default null,
  p_edad       public.rango_edad      default null,
  p_sexo       public.sexo_mascota    default null,
  p_actividad  public.nivel_actividad default null
)
returns table (
  id                 uuid,
  nombre             text,
  especie            public.especie_mascota,
  tamano             public.tamano_mascota,
  edad_anios         smallint,
  edad_meses         smallint,
  sexo               public.sexo_mascota,
  actividad          public.nivel_actividad,
  refugio_id         uuid,
  refugio_nombre     text,
  refugio_ciudad     text,
  foto_principal     text,
  cumplidos          integer,
  espacio_cumple     boolean,
  tiempo_cumple      boolean,
  experiencia_cumple boolean,
  compromiso_cumple  boolean,
  ninos_cumple       boolean,
  mascotas_cumple    boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  select
    m.id,
    m.nombre,
    m.especie,
    m.tamano,
    m.edad_anios,
    m.edad_meses,
    m.sexo,
    m.actividad,
    r.id as refugio_id,
    r.nombre as refugio_nombre,
    r.ciudad as refugio_ciudad,
    (select mf.storage_path from public.mascota_fotos mf where mf.mascota_id = m.id order by mf.orden limit 1) as foto_principal,
    c.cumplidos,
    c.espacio_cumple,
    c.tiempo_cumple,
    c.experiencia_cumple,
    c.compromiso_cumple,
    c.ninos_cumple,
    c.mascotas_cumple
  from public.perfiles_compatibilidad p
  join public.mascotas m on true
  join public.refugios r on r.id = m.refugio_id
  cross join lateral public.calcular_compatibilidad(
    p.espacio,
    p.horas_en_casa,
    p.experiencia,
    p.compromiso,
    p.hay_ninos,
    p.tiene_otras_mascotas,
    m.req_espacio_min,
    m.req_horas_min,
    m.req_experiencia,
    m.req_compromiso,
    m.compatible_ninos,
    m.compatible_otras_mascotas
  ) c
  where p.adoptante_id = auth.uid()
    and r.estado = 'activo'
    and m.estado = 'disponible'
    and m.eliminada_en is null
    and (p_refugio_id is null or m.refugio_id = p_refugio_id)
    and (p_especie    is null or m.especie    = p_especie)
    and (p_tamano     is null or m.tamano     = p_tamano)
    and (p_edad       is null or public.grupo_edad(m.edad_total_meses) = p_edad)
    and (p_sexo       is null or m.sexo       = p_sexo)
    and (p_actividad  is null or m.actividad  = p_actividad)
    and c.cumplidos >= 4
  order by c.cumplidos desc, m.creado_en desc;
$$;

-- ---------- Seguridad por omisión (RNF-07) ----------
alter table public.perfiles_compatibilidad enable row level security;
alter table public.mascotas                enable row level security;
alter table public.mascota_fotos           enable row level security;
