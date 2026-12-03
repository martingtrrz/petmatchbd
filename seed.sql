-- =====================================================================
-- PetMatch · Datos semilla (RNF-32, S-09)
-- Corre automáticamente sobre una base limpia con: npx supabase db reset
--
-- Cuentas de prueba (contraseña para todas: PetMatch2026!):
--   Super Admin        : super@petmatch.local
--   Admin Refugio Act. : sol@petmatch.local        (Refugio Sol - Activo)
--   Representante Pend.: huellitas@petmatch.local  (Huellitas Felices - Pendiente)
--   Admin Refugio Susp.: esperanza@petmatch.local  (Esperanza Animal - Suspendido)
--   Adoptante 1        : ana@petmatch.local        (casos 3, 4, 5 y 6 de RN-05)
--   Adoptante 2        : carlos@petmatch.local     (perfil amplio)
-- =====================================================================

do $$
declare
  v_pass text := extensions.crypt('PetMatch2026!', extensions.gen_salt('bf'));
  v_hoy  date := public.hoy_sonora();

  -- Usuarios
  u_super     uuid := '00000000-0000-0000-0000-000000000001';
  u_sol       uuid := '00000000-0000-0000-0000-000000000002';
  u_huellitas uuid := '00000000-0000-0000-0000-000000000003';
  u_esperanza uuid := '00000000-0000-0000-0000-000000000004';
  u_ana       uuid := '00000000-0000-0000-0000-000000000005';
  u_carlos    uuid := '00000000-0000-0000-0000-000000000006';

  -- Refugios
  r_sol       uuid := '10000000-0000-0000-0000-000000000001';
  r_huellitas uuid := '10000000-0000-0000-0000-000000000002';
  r_esperanza uuid := '10000000-0000-0000-0000-000000000003';

  -- Mascotas (12 totales)
  m_luna   uuid := '20000000-0000-0000-0000-000000000001';
  m_pelusa uuid := '20000000-0000-0000-0000-000000000002';
  m_canela uuid := '20000000-0000-0000-0000-000000000003';
  m_thor   uuid := '20000000-0000-0000-0000-000000000004';
  m_milo   uuid := '20000000-0000-0000-0000-000000000005';
  m_nala   uuid := '20000000-0000-0000-0000-000000000006';
  m_simba  uuid := '20000000-0000-0000-0000-000000000007';
  m_kobe   uuid := '20000000-0000-0000-0000-000000000008';
  m_coco   uuid := '20000000-0000-0000-0000-000000000009';
  m_tigre  uuid := '20000000-0000-0000-0000-000000000010';
  m_kira   uuid := '20000000-0000-0000-0000-000000000011';
  m_max    uuid := '20000000-0000-0000-0000-000000000012';

  -- Solicitudes y adopciones
  s_ana_luna   uuid := '30000000-0000-0000-0000-000000000001';
  s_carlos_thor uuid := '30000000-0000-0000-0000-000000000002';
  s_ana_tigre  uuid := '30000000-0000-0000-0000-000000000003';
  a_ana_tigre  uuid := '40000000-0000-0000-0000-000000000001';
  v_hito_90    uuid;

  v_snap_ana jsonb := '{"espacio":"medio","horas_en_casa":4,"experiencia":"basica","compromiso":"medio","hay_ninos":true,"tiene_otras_mascotas":false}'::jsonb;
  v_snap_car jsonb := '{"espacio":"amplio","horas_en_casa":8,"experiencia":"amplia","compromiso":"alto","hay_ninos":false,"tiene_otras_mascotas":true}'::jsonb;

  u_rec record;
begin
  -- 1. Cuentas en auth.users + auth.identities (el trigger crea perfiles)
  for u_rec in
    select * from (values
      (u_super,     'super@petmatch.local',     'Super Admin',       'adoptante'),
      (u_sol,       'sol@petmatch.local',       'Laura Morales',     'representante'),
      (u_huellitas, 'huellitas@petmatch.local', 'Pedro Gómez',       'representante'),
      (u_esperanza, 'esperanza@petmatch.local', 'Sofia Ruiz',        'representante'),
      (u_ana,       'ana@petmatch.local',       'Ana López',         'adoptante'),
      (u_carlos,    'carlos@petmatch.local',    'Carlos Vega',       'adoptante')
    ) as t(uid, mail, nombre, rol_meta)
  loop
    insert into auth.users (
      instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      confirmation_token, recovery_token, email_change_token_new, email_change,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at
    ) values (
      '00000000-0000-0000-0000-000000000000',
      u_rec.uid, 'authenticated', 'authenticated', u_rec.mail, v_pass, now(),
      '', '', '', '',
      jsonb_build_object('provider', 'email', 'providers', array['email'], 'rol', u_rec.rol_meta),
      jsonb_build_object('nombre', u_rec.nombre),
      now(), now()
    );

    insert into auth.identities (provider_id, user_id, identity_data, provider, created_at, updated_at)
    values (
      u_rec.uid::text, u_rec.uid,
      jsonb_build_object('sub', u_rec.uid::text, 'email', u_rec.mail, 'email_verified', true),
      'email', now(), now()
    );
  end loop;

  -- Asignar roles finales de prueba (RN-03: super_admin lo crea la instalación)
  update public.perfiles set rol = 'super_admin' where id = u_super;

  -- 2. Tres refugios: uno activo, uno pendiente y uno suspendido (RNF-32)
  insert into public.refugios (
    id, responsable_id, nombre, nombre_responsable, correo, telefono, ciudad, direccion,
    descripcion, estado, motivo_estado, stripe_account_id, stripe_estado, enviada_en, resuelta_en
  ) values
    (
      r_sol, u_sol, 'Refugio Sol', 'Laura Morales', 'sol@petmatch.local', '6535341122',
      'San Luis Río Colorado', 'Av. Hidalgo 420, Col. Centro',
      'Rescatamos perros y gatos de la región y promovemos la adopción responsable.',
      'activo', null, 'acct_seed_sol_001', 'vinculada', now() - interval '30 days', now() - interval '28 days'
    ),
    (
      r_huellitas, u_huellitas, 'Huellitas Felices', 'Pedro Gómez', 'huellitas@petmatch.local', '6535348899',
      'San Luis Río Colorado', 'Calle 12 #310, Col. Comercial',
      'Asociación civil dedicada al rescate y rehabilitación animal.',
      'pendiente_verificacion', null, null, 'sin_vincular', now() - interval '2 days', null
    ),
    (
      r_esperanza, u_esperanza, 'Esperanza Animal', 'Sofia Ruiz', 'esperanza@petmatch.local', '6865553344',
      'Mexicali', 'Blvd. Benito Juárez 900',
      'Refugio temporal en revisión administrativa.',
      'suspendido', 'Documentación de domicilio vencida; en espera de actualización.', null, 'sin_vincular', now() - interval '40 days', now() - interval '38 days'
    );

  update public.perfiles set rol = 'admin_refugio' where id in (u_sol, u_esperanza);

  -- Documentos y fotos de ejemplo (3 documentos + 3 fotos para Huellitas pendiente)
  insert into public.documentos_refugio (refugio_id, tipo, storage_path, nombre_archivo, mime_type, tamano_bytes) values
    (r_huellitas, 'identificacion',        r_huellitas || '/ine.pdf',        'ine.pdf',        'application/pdf', 220000),
    (r_huellitas, 'comprobante_domicilio', r_huellitas || '/domicilio.pdf',  'domicilio.pdf',  'application/pdf', 180000),
    (r_huellitas, 'constancia_existencia', r_huellitas || '/acta.pdf',       'acta.pdf',       'application/pdf', 340000),
    (r_huellitas, 'foto',                  r_huellitas || '/instalacion1.jpg','instalacion1.jpg','image/jpeg',    410000),
    (r_huellitas, 'foto',                  r_huellitas || '/instalacion2.jpg','instalacion2.jpg','image/jpeg',    395000),
    (r_huellitas, 'foto',                  r_huellitas || '/instalacion3.jpg','instalacion3.jpg','image/jpeg',    430000);

  -- 3. Dos adoptantes con perfiles distintos (RNF-32)
  insert into public.perfiles_compatibilidad (adoptante_id, espacio, horas_en_casa, experiencia, compromiso, hay_ninos, tiene_otras_mascotas)
  values
    (u_ana,    'medio',  4, 'basica', 'medio', true,  false),
    (u_carlos, 'amplio', 8, 'amplia', 'alto',  false, true);

  -- 4. Doce mascotas con requisitos completos (RNF-32)
  --    Refugio Esperanza (suspendido) debe estar temporalmente activo para pasar el trigger de alta,
  --    o bien se insertan sus mascotas antes de suspender. En seed simulamos publicación previa a la suspensión.
  update public.refugios set estado = 'activo', motivo_estado = null where id = r_esperanza;

  insert into public.mascotas (
    id, refugio_id, nombre, especie, tamano, edad_anios, edad_meses, sexo, actividad, descripcion,
    req_espacio_min, req_horas_min, req_experiencia, req_compromiso, compatible_ninos, compatible_otras_mascotas
  ) values
    -- Para Ana (medio, 4h, basica, medio, niños=true, otras=false):
    (m_luna,   r_sol, 'Luna',   'perro', 'mediano', 2, 3,  'hembra', 'medio', 'Cariñosa y tranquila, ideal para caminatas por la tarde.',       'reducido', 3, 'ninguna', 'bajo',  true,  true),  -- 6/6
    (m_pelusa, r_sol, 'Pelusa', 'gato',  'pequeno', 0, 10, 'hembra', 'bajo',  'Gatita dormilona que se adapta muy bien a espacios interiores.', 'reducido', 1, 'ninguna', 'bajo',  true,  true),  -- 6/6
    (m_canela, r_sol, 'Canela', 'perro', 'pequeno', 5, 0,  'hembra', 'bajo',  'Adulta tranquila, ya sabe pasear con correa.',                    'medio',    4, 'basica',  'medio', true,  true),  -- 6/6
    (m_thor,   r_sol, 'Thor',   'perro', 'grande',  4, 0,  'macho',  'alto',  'Enérgico y leal; disfruta correr en espacios abiertos.',         'amplio',   3, 'basica',  'medio', true,  true),  -- 5/6 (espacio)
    (m_milo,   r_sol, 'Milo',   'gato',  'pequeno', 0, 8,  'macho',  'alto',  'Cachorro muy juguetón y curioso.',                               'reducido', 2, 'amplia',  'medio', true,  true),  -- 5/6 (exp)
    (m_nala,   r_sol, 'Nala',   'perro', 'mediano', 5, 6,  'hembra', 'medio', 'Noble y obediente; requiere rutina constante.',                  'medio',    4, 'basica',  'alto',  true,  true),  -- 5/6 (comp)
    (m_simba,  r_sol, 'Simba',  'gato',  'mediano', 3, 0,  'macho',  'medio', 'Sociable, disfruta compañía gran parte del día.',                'amplio',   6, 'basica',  'medio', true,  true),  -- 4/6 (espacio, horas)
    (m_kobe,   r_sol, 'Kobe',   'perro', 'grande',  2, 0,  'macho',  'alto',  'Necesita espacio amplio y dueño con experiencia.',               'amplio',   4, 'amplia',  'medio', true,  true),  -- 4/6 (espacio, exp)
    (m_coco,   r_sol, 'Coco',   'otra',  'pequeno', 1, 6,  'macho',  'medio', 'Conejo activo que requiere patio y alta atención diaria.',       'amplio',   8, 'basica',  'alto',  true,  true),  -- 3/6 (no aparece a Ana)
    (m_tigre,  r_sol, 'Tigre',  'gato',  'mediano', 4, 2,  'macho',  'bajo',  'Gato dócil ya adoptado para seguimiento de hitos.',              'reducido', 2, 'ninguna', 'bajo',  true,  true),  -- adoptada
    -- Refugio suspendido (no aparecen en Explorar, RF-17):
    (m_kira,   r_esperanza, 'Kira', 'gato',  'pequeno', 1, 2, 'hembra', 'medio', 'Gatita de refugio suspendido.',  'reducido', 1, 'ninguna', 'bajo', true, true),
    (m_max,    r_esperanza, 'Max',  'perro', 'grande',  8, 6, 'macho',  'bajo',  'Senior de refugio suspendido.',  'medio',    2, 'ninguna', 'bajo', true, true);

  insert into public.mascota_fotos (mascota_id, storage_path, mime_type, tamano_bytes, orden) values
    (m_luna,   r_sol || '/' || m_luna   || '/1.jpg', 'image/jpeg', 250000, 1),
    (m_pelusa, r_sol || '/' || m_pelusa || '/1.jpg', 'image/jpeg', 240000, 1),
    (m_canela, r_sol || '/' || m_canela || '/1.jpg', 'image/jpeg', 260000, 1),
    (m_thor,   r_sol || '/' || m_thor   || '/1.jpg', 'image/jpeg', 310000, 1),
    (m_milo,   r_sol || '/' || m_milo   || '/1.jpg', 'image/jpeg', 220000, 1),
    (m_nala,   r_sol || '/' || m_nala   || '/1.jpg', 'image/jpeg', 280000, 1),
    (m_simba,  r_sol || '/' || m_simba  || '/1.jpg', 'image/jpeg', 270000, 1),
    (m_kobe,   r_sol || '/' || m_kobe   || '/1.jpg', 'image/jpeg', 320000, 1),
    (m_coco,   r_sol || '/' || m_coco   || '/1.jpg', 'image/jpeg', 210000, 1),
    (m_tigre,  r_sol || '/' || m_tigre  || '/1.jpg', 'image/jpeg', 245000, 1),
    (m_kira,   r_esperanza || '/' || m_kira || '/1.jpg', 'image/jpeg', 215000, 1),
    (m_max,    r_esperanza || '/' || m_max  || '/1.jpg', 'image/jpeg', 295000, 1);

  -- Volver Esperanza Animal a suspendido
  update public.refugios
  set estado = 'suspendido',
      motivo_estado = 'Documentación de domicilio vencida; en espera de actualización.'
  where id = r_esperanza;

  -- 5. Solicitudes, contrato, adopción entregada hace 90 días y entrevistas
  insert into public.solicitudes_adopcion (
    id, mascota_id, adoptante_id, refugio_id, motivo_adopcion, tipo_vivienda,
    personas_hogar, direccion_domicilio, acepta_seguimiento, perfil_snapshot
  ) values
    (s_ana_luna,    m_luna,  u_ana,    r_sol, 'Queremos darle un hogar amoroso a Luna.',   'Casa', 3, 'Calle Álamo 123, Col. Centro, SLRC', true, v_snap_ana),
    (s_carlos_thor, m_thor,  u_carlos, r_sol, 'Tengo patio amplio y corro diario.',       'Casa', 1, 'Av. Sonora 88, Col. Burócrata, SLRC', true, v_snap_car),
    (s_ana_tigre,   m_tigre, u_ana,    r_sol, 'Buscamos un gato tranquilo para la casa.',  'Casa', 3, 'Calle Álamo 123, Col. Centro, SLRC', true, v_snap_ana);

  -- Aprobar la de Tigre, generar contrato y registrar entrega hace 90 días (RNF-32)
  update public.solicitudes_adopcion
  set estado = 'aprobada', resuelta_por = u_sol
  where id = s_ana_tigre;

  insert into public.contratos (solicitud_id, refugio_id, mascota_id, adoptante_id, condiciones, datos_snapshot, generado_por)
  values (
    s_ana_tigre, r_sol, m_tigre, u_ana,
    'El adoptante acepta brindar cuidados veterinarios y cumplir los 5 hitos de seguimiento.',
    jsonb_build_object('adoptante', 'Ana López', 'mascota', 'Tigre', 'refugio', 'Refugio Sol'),
    u_sol
  );

  insert into public.adopciones (id, solicitud_id, mascota_id, refugio_id, adoptante_id, fecha_entrega, registrada_por)
  values (a_ana_tigre, s_ana_tigre, m_tigre, r_sol, u_ana, v_hoy - 90, u_sol);

  -- Con entrega hace 90 días:
  --   7d  -> completado (simulando que Ana lo registró a tiempo)
  --   30d -> vencido (ya lo dejó así el trigger + alerta al refugio)
  --   90d -> disponible (justo hoy)
  --   180d, 365d -> pendiente
  alter table public.hitos disable trigger hitos_antes_update;
  update public.hitos
  set estado = 'completado',
      estado_salud = 'excelente',
      adaptacion = 'buena',
      comentarios = 'Tigre se adaptó muy bien en su primera semana.',
      foto_path = a_ana_tigre || '/7.jpg',
      foto_mime_type = 'image/jpeg',
      foto_tamano_bytes = 350000,
      completado_en = (v_hoy - 83)::timestamptz,
      vencido_en = null
  where adopcion_id = a_ana_tigre and dias = 7;
  alter table public.hitos enable trigger hitos_antes_update;

  -- Ejecutar tareas programadas para asegurar alertas y recordatorios al día
  perform public.ejecutar_tareas_programadas();

  -- Entrevistas de prueba: 1 de adopción (mañana 5 p. m.) y 1 de hito 90d (en 3 días 11 a. m.)
  select id into v_hito_90 from public.hitos where adopcion_id = a_ana_tigre and dias = 90;

  insert into public.entrevistas (tipo, solicitud_id, refugio_id, adoptante_id, direccion_domicilio, fecha_hora, agendada_por)
  values (
    'adopcion', s_ana_luna, r_sol, u_ana, 'Calle Álamo 123, Col. Centro, SLRC',
    ((v_hoy + 1)::timestamp + time '17:00') at time zone 'America/Hermosillo',
    u_sol
  );

  insert into public.entrevistas (tipo, solicitud_id, hito_id, refugio_id, adoptante_id, direccion_domicilio, fecha_hora, agendada_por)
  values (
    'hito', s_ana_tigre, v_hito_90, r_sol, u_ana, 'Calle Álamo 123, Col. Centro, SLRC',
    ((v_hoy + 3)::timestamp + time '11:00') at time zone 'America/Hermosillo',
    u_sol
  );

  -- Donaciones de prueba (única y post-adopción exitosas)
  insert into public.donaciones (donante_id, refugio_id, tipo, monto, estado, stripe_payment_intent_id, confirmada_en)
  values (u_ana, r_sol, 'unica', 200, 'exitosa', 'pi_seed_001', now() - interval '20 days');

  insert into public.donaciones (donante_id, refugio_id, adopcion_id, tipo, monto, estado, stripe_payment_intent_id, confirmada_en)
  values (u_ana, r_sol, a_ana_tigre, 'post_adopcion', 500, 'exitosa', 'pi_seed_002', now() - interval '10 days');
end $$;
