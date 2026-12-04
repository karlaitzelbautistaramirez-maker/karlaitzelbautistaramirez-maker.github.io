--
-- Eke · Base de datos de la tienda (Supabase / PostgreSQL)
--
-- Cómo aplicarlo: Supabase → SQL Editor → New query → pegar todo → Run.
-- Se puede ejecutar varias veces: no borra pedidos ni reinicia existencias.
--
-- Seguridad:
--   * Todas las tablas tienen Row Level Security (RLS) activado.
--   * El navegador solo usa la llave pública "anon" y solo puede:
--       - leer el inventario (productos),
--       - llamar a las funciones crear_pedido, crear_ticket, consultar_folio y suscribir.
--   * Nadie puede listar pedidos, tickets ni correos desde la web.
--   * Los precios, el envío y el total se calculan aquí, no en el navegador,
--     así que un cliente no puede alterar lo que paga.
--

-- tablas
create table if not exists public.productos (
  slug         text primary key,
  nombre       text not null,
  precio       numeric(10,2) not null check (precio >= 0),
  existencias  integer not null check (existencias >= 0),
  actualizado  timestamptz not null default now()
);

create table if not exists public.envios (
  id            text primary key,
  etiqueta      text not null,
  costo         numeric(10,2) not null check (costo >= 0),
  gratis_desde  numeric(10,2)
);

create table if not exists public.pedidos (
  folio      text primary key,
  creado     timestamptz not null default now(),
  cliente    jsonb not null,
  productos  jsonb not null,
  subtotal   numeric(10,2) not null,
  envio      jsonb not null,
  total      numeric(10,2) not null,
  pago       text not null check (pago in ('mercadopago', 'paypal', 'spei', 'efectivo')),
  -- 0 Recibido · 1 En preparación · 2 En camino · 3 Entregado
  estado     smallint not null default 0 check (estado between 0 and 3)
);

create table if not exists public.tickets (
  folio        text primary key,
  creado       timestamptz not null default now(),
  tipo         text not null check (tipo in ('incidente', 'solicitud', 'consulta')),
  categoria    text not null,
  impacto      text not null check (impacto in ('alto', 'medio', 'bajo')),
  urgencia     text not null check (urgencia in ('alta', 'media', 'baja')),
  prioridad    text not null check (prioridad in ('P1', 'P2', 'P3', 'P4')),
  nombre       text not null,
  correo       text not null,
  pedido       text,
  asunto       text not null,
  descripcion  text not null,
  -- 0 Registrado · 1 Clasificado · 2 En atención · 3 Resuelto · 4 Cerrado
  estado       smallint not null default 1 check (estado between 0 and 4)
);

create table if not exists public.suscriptores (
  correo  text primary key,
  creado  timestamptz not null default now()
);

create index if not exists pedidos_creado_idx on public.pedidos (creado desc);
create index if not exists tickets_creado_idx on public.tickets (creado desc);

-- seguridad (RLS)
alter table public.productos    enable row level security;
alter table public.envios       enable row level security;
alter table public.pedidos      enable row level security;
alter table public.tickets      enable row level security;
alter table public.suscriptores enable row level security;

-- Sin acceso directo a las tablas desde la web, salvo leer el inventario.
revoke all on public.productos, public.envios, public.pedidos, public.tickets, public.suscriptores from anon, authenticated;
grant select on public.productos to anon, authenticated;

drop policy if exists "inventario visible para todos" on public.productos;
create policy "inventario visible para todos" on public.productos
  for select to anon, authenticated using (true);

-- datos iniciales
-- "on conflict do nothing": volver a ejecutar el script no reinicia las existencias.
insert into public.productos (slug, nombre, precio, existencias) values
  ('enchiladas-de-huejutla-orden-tradicional', 'Enchiladas de Huejutla (Orden tradicional)', 140, 60),
  ('paquete-familiar-eke',                     'Paquete Familiar Eke',                       360, 25),
  ('enchiladas-con-cecina',                    'Enchiladas con Cecina',                      170, 40),
  ('salsa-huasteca-eke-250-ml',                'Salsa Huasteca Eke (250 ml)',                 65, 120),
  ('paquete-pareja-eke',                       'Paquete Pareja Eke',                         260, 30),
  ('paquete-fiesta-eke-24-enchiladas',         'Paquete Fiesta Eke (24 enchiladas)',         680, 12),
  ('orden-de-enchiladas-sencillas',            'Orden de Enchiladas Sencillas',               95, 60),
  ('salsa-huasteca-eke-500-ml',                'Salsa Huasteca Eke (500 ml)',                115, 6)
on conflict (slug) do nothing;

insert into public.envios (id, etiqueta, costo, gratis_desde) values
  ('recoger',  'Recoger en tienda (Huejutla)',              0,   null),
  ('local',    'Entrega a domicilio en Huejutla',           35,  null),
  ('nacional', 'Envío nacional por paquetería (2-4 días)',  149, 800)
on conflict (id) do update set etiqueta = excluded.etiqueta, costo = excluded.costo, gratis_desde = excluded.gratis_desde;

-- crear_pedido
-- Valida y descuenta existencias en una sola transacción: si un producto no
-- alcanza, no se descuenta nada y el pedido no se registra.
create or replace function public.crear_pedido(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item     jsonb;
  v_qty      integer;
  v_prod     record;
  v_env      record;
  v_items    jsonb := '[]'::jsonb;
  v_subtotal numeric(10,2) := 0;
  v_costo    numeric(10,2);
  v_folio    text;
  v_intentos integer := 0;
begin
  if jsonb_typeof(p -> 'productos') is distinct from 'array'
     or jsonb_array_length(p -> 'productos') = 0
     or jsonb_array_length(p -> 'productos') > 20 then
    raise exception 'PEDIDO_INVALIDO: el carrito está vacío o tiene demasiados productos';
  end if;
  if coalesce(p ->> 'pago', '') not in ('mercadopago', 'paypal', 'spei', 'efectivo') then
    raise exception 'PEDIDO_INVALIDO: forma de pago no válida';
  end if;
  if jsonb_typeof(p -> 'cliente') is distinct from 'object' or length((p -> 'cliente')::text) > 4000 then
    raise exception 'PEDIDO_INVALIDO: datos del cliente no válidos';
  end if;

  select * into v_env from envios where id = p ->> 'envio';
  if not found then
    raise exception 'PEDIDO_INVALIDO: forma de envío no válida';
  end if;
  if v_env.id = 'nacional' and p ->> 'pago' = 'efectivo' then
    raise exception 'PEDIDO_INVALIDO: el pago en efectivo no aplica para envío nacional';
  end if;

  for v_item in select * from jsonb_array_elements(p -> 'productos') loop
    v_qty := (v_item ->> 'cantidad')::integer;
    if v_qty is null or v_qty < 1 or v_qty > 50 then
      raise exception 'PEDIDO_INVALIDO: cantidad no válida';
    end if;
    update productos
       set existencias = existencias - v_qty, actualizado = now()
     where slug = v_item ->> 'slug' and existencias >= v_qty
    returning slug, nombre, precio into v_prod;
    if not found then
      raise exception 'SIN_EXISTENCIA:%', v_item ->> 'slug';
    end if;
    v_subtotal := v_subtotal + v_prod.precio * v_qty;
    v_items := v_items || jsonb_build_object('slug', v_prod.slug, 'nombre', v_prod.nombre, 'precio', v_prod.precio, 'cantidad', v_qty);
  end loop;

  v_costo := case when v_env.gratis_desde is not null and v_subtotal >= v_env.gratis_desde then 0 else v_env.costo end;

  loop
    v_folio := 'EKE-' || to_char(now() at time zone 'America/Mexico_City', 'YYYYMMDD') || '-'
               || lpad(floor(random() * 10000)::integer::text, 4, '0');
    begin
      insert into pedidos (folio, cliente, productos, subtotal, envio, total, pago)
      values (v_folio, p -> 'cliente', v_items, v_subtotal,
              jsonb_build_object('id', v_env.id, 'label', v_env.etiqueta, 'cost', v_costo),
              v_subtotal + v_costo, p ->> 'pago');
      exit;
    exception when unique_violation then
      v_intentos := v_intentos + 1;
      if v_intentos > 5 then raise; end if;
    end;
  end loop;

  return jsonb_build_object(
    'folio', v_folio, 'productos', v_items, 'subtotal', v_subtotal,
    'envio', jsonb_build_object('id', v_env.id, 'label', v_env.etiqueta, 'cost', v_costo),
    'total', v_subtotal + v_costo);
end;
$$;

-- crear_ticket
-- La prioridad se calcula aquí con la matriz impacto × urgencia (ITIL).
create or replace function public.crear_ticket(t jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_prioridad text;
  v_folio     text;
  v_intentos  integer := 0;
begin
  if coalesce(t ->> 'tipo', '') not in ('incidente', 'solicitud', 'consulta')
     or coalesce(t ->> 'impacto', '') not in ('alto', 'medio', 'bajo')
     or coalesce(t ->> 'urgencia', '') not in ('alta', 'media', 'baja') then
    raise exception 'TICKET_INVALIDO: tipo, impacto o urgencia no válidos';
  end if;
  if length(coalesce(t ->> 'asunto', '')) not between 3 and 200
     or length(coalesce(t ->> 'descripcion', '')) not between 3 and 4000
     or length(coalesce(t ->> 'nombre', '')) not between 1 and 120
     or coalesce(t ->> 'correo', '') !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'TICKET_INVALIDO: faltan datos o el correo no es válido';
  end if;

  v_prioridad := case (t ->> 'impacto') || '-' || (t ->> 'urgencia')
    when 'alto-alta'  then 'P1' when 'alto-media'  then 'P2' when 'alto-baja'  then 'P3'
    when 'medio-alta' then 'P2' when 'medio-media' then 'P3' when 'medio-baja' then 'P4'
    when 'bajo-alta'  then 'P3' else 'P4' end;

  loop
    v_folio := 'TCK-' || lpad(floor(random() * 100000)::integer::text, 5, '0');
    begin
      insert into tickets (folio, tipo, categoria, impacto, urgencia, prioridad, nombre, correo, pedido, asunto, descripcion)
      values (v_folio, t ->> 'tipo', left(coalesce(t ->> 'categoria', 'General'), 60), t ->> 'impacto', t ->> 'urgencia',
              v_prioridad, t ->> 'nombre', lower(t ->> 'correo'), nullif(left(coalesce(t ->> 'pedido', ''), 40), ''),
              t ->> 'asunto', t ->> 'descripcion');
      exit;
    exception when unique_violation then
      v_intentos := v_intentos + 1;
      if v_intentos > 5 then raise; end if;
    end;
  end loop;

  return jsonb_build_object('folio', v_folio, 'prioridad', v_prioridad);
end;
$$;

-- consultar_folio
-- Devuelve un pedido o ticket por su folio exacto, sin datos de contacto.
create or replace function public.consultar_folio(p_folio text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select jsonb_build_object(
        'clase', 'pedido', 'folio', x.folio, 'fecha', x.creado, 'productos', x.productos,
        'subtotal', x.subtotal, 'envio', x.envio, 'total', x.total, 'pago', x.pago,
        'estado', x.estado, 'nombre', split_part(coalesce(x.cliente ->> 'name', ''), ' ', 1))
       from pedidos x where x.folio = upper(trim(p_folio))),
    (select jsonb_build_object(
        'clase', 'ticket', 'folio', x.folio, 'fecha', x.creado, 'tipo', x.tipo, 'categoria', x.categoria,
        'prioridad', x.prioridad, 'asunto', x.asunto, 'estado', x.estado)
       from tickets x where x.folio = upper(trim(p_folio))));
$$;

-- suscribir (boletín)
create or replace function public.suscribir(p_correo text)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(p_correo, '') !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(p_correo) > 200 then
    raise exception 'CORREO_INVALIDO';
  end if;
  insert into suscriptores (correo) values (lower(trim(p_correo))) on conflict do nothing;
  return true;
end;
$$;

-- permisos de las funciones
revoke all on function public.crear_pedido(jsonb)    from public;
revoke all on function public.crear_ticket(jsonb)    from public;
revoke all on function public.consultar_folio(text)  from public;
revoke all on function public.suscribir(text)        from public;
grant execute on function public.crear_pedido(jsonb)   to anon, authenticated;
grant execute on function public.crear_ticket(jsonb)   to anon, authenticated;
grant execute on function public.consultar_folio(text) to anon, authenticated;
grant execute on function public.suscribir(text)       to anon, authenticated;

-- Comprobación: debe mostrar los 8 productos con sus existencias.
select slug, precio, existencias from public.productos order by slug;
