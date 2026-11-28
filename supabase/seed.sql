-- Datos ficticios para desarrollo local. Nunca usar en produccion.
-- Cuentas de prueba (todas): Garage123!
-- admin.demo@garagesales.local, vendedor.demo@garagesales.local,
-- comprador.demo@garagesales.local

begin;

insert into auth.users (
  instance_id, id, aud, role, email, encrypted_password,
  email_confirmed_at, confirmation_token, recovery_token,
  email_change_token_new, email_change, email_change_token_current,
  phone_change, phone_change_token, reauthentication_token,
  raw_app_meta_data, raw_user_meta_data,
  created_at, updated_at, is_sso_user, is_anonymous
) values
  ('00000000-0000-0000-0000-000000000000', '10000000-0000-4000-8000-000000000001', 'authenticated', 'authenticated', 'admin.demo@garagesales.local', extensions.crypt('Garage123!', extensions.gen_salt('bf')), now(), '', '', '', '', '', '', '', '', '{"provider":"email","providers":["email"]}', '{"name":"Admin Demo"}', now(), now(), false, false),
  ('00000000-0000-0000-0000-000000000000', '10000000-0000-4000-8000-000000000002', 'authenticated', 'authenticated', 'vendedor.demo@garagesales.local', extensions.crypt('Garage123!', extensions.gen_salt('bf')), now(), '', '', '', '', '', '', '', '', '{"provider":"email","providers":["email"]}', '{"name":"Valeria Vendedora"}', now(), now(), false, false),
  ('00000000-0000-0000-0000-000000000000', '10000000-0000-4000-8000-000000000003', 'authenticated', 'authenticated', 'comprador.demo@garagesales.local', extensions.crypt('Garage123!', extensions.gen_salt('bf')), now(), '', '', '', '', '', '', '', '', '{"provider":"email","providers":["email"]}', '{"name":"Camila Compradora"}', now(), now(), false, false)
on conflict (id) do update set
  email = excluded.email,
  encrypted_password = excluded.encrypted_password,
  email_confirmed_at = excluded.email_confirmed_at,
  confirmation_token = '',
  recovery_token = '',
  email_change_token_new = '',
  email_change = '',
  email_change_token_current = '',
  phone_change = '',
  phone_change_token = '',
  reauthentication_token = '',
  raw_user_meta_data = excluded.raw_user_meta_data,
  updated_at = now();

select set_config('app.allow_role_change', 'on', true);

insert into public.profiles (id, name, phone, role, suspended) values
  ('10000000-0000-4000-8000-000000000001', 'Admin Demo', '70000001', 'admin', false),
  ('10000000-0000-4000-8000-000000000002', 'Valeria Vendedora', '70000002', 'seller', false),
  ('10000000-0000-4000-8000-000000000003', 'Camila Compradora', '70000003', 'buyer', false)
on conflict (id) do update set
  name = excluded.name,
  phone = excluded.phone,
  role = excluded.role,
  suspended = false;

insert into public.stores (id, owner_id, name, description, seller_kind, pickup_info, status)
values (
  '20000000-0000-4000-8000-000000000001',
  '10000000-0000-4000-8000-000000000002',
  'El Garaje de Valeria',
  'Hallazgos seleccionados, ropa y objetos en excelente estado.',
  'individual',
  'Coordinar retiro en la zona central de Santa Cruz.',
  'approved'
)
on conflict (id) do update set
  name = excluded.name,
  description = excluded.description,
  seller_kind = excluded.seller_kind,
  pickup_info = excluded.pickup_info,
  status = 'approved';

-- Se insertan en borrador, se registra una imagen local de muestra y luego se publican.
insert into public.products (id, store_id, sku, title, description, category, condition, size, price_cents, stock, status)
values
  ('30000000-0000-4000-8000-000000000001', '20000000-0000-4000-8000-000000000001', 'DEMO-ROPA-001', 'Campera de mezclilla vintage', 'Campera clásica en muy buen estado, ideal para media estación.', 'ropa', 'used', 'M', 8500, 1, 'draft'),
  ('30000000-0000-4000-8000-000000000002', '20000000-0000-4000-8000-000000000001', 'DEMO-CALZADO-001', 'Zapatillas urbanas', 'Cómodas y cuidadas, con poco uso.', 'calzado', 'used', '38', 12000, 1, 'draft'),
  ('30000000-0000-4000-8000-000000000003', '20000000-0000-4000-8000-000000000001', 'DEMO-ACC-001', 'Cartera artesanal', 'Cartera de cuero sintético, espaciosa y liviana.', 'accesorios', 'used', '', 6500, 2, 'draft'),
  ('30000000-0000-4000-8000-000000000004', '20000000-0000-4000-8000-000000000001', 'DEMO-HOGAR-001', 'Licuadora familiar', 'Licuadora de 1.5 litros, probada y funcionando.', 'electrodomesticos', 'used', '', 14000, 1, 'draft'),
  ('30000000-0000-4000-8000-000000000005', '20000000-0000-4000-8000-000000000001', 'DEMO-PC-001', 'Teclado mecánico compacto', 'Teclado USB compacto con iluminación y cable incluido.', 'computacion', 'used', '', 22000, 1, 'draft'),
  ('30000000-0000-4000-8000-000000000006', '20000000-0000-4000-8000-000000000001', 'DEMO-AUDIO-001', 'Audífonos Bluetooth', 'Audífonos inalámbricos con estuche de carga.', 'tv_audio', 'used', '', 9500, 3, 'draft'),
  ('30000000-0000-4000-8000-000000000007', '20000000-0000-4000-8000-000000000001', 'DEMO-OTROS-001', 'Set de tazas de cerámica', 'Juego de cuatro tazas artesanales en tonos cálidos.', 'otros', 'new', '', 4000, 2, 'draft')
on conflict (id) do update set
  title = excluded.title,
  description = excluded.description,
  category = excluded.category,
  condition = excluded.condition,
  size = excluded.size,
  price_cents = excluded.price_cents,
  stock = excluded.stock,
  status = 'draft';

insert into public.product_images (product_id, path, position) values
  ('30000000-0000-4000-8000-000000000001', '20000000-0000-4000-8000-000000000001/30000000-0000-4000-8000-000000000001/ropa.svg', 0),
  ('30000000-0000-4000-8000-000000000002', '20000000-0000-4000-8000-000000000001/30000000-0000-4000-8000-000000000002/calzado.svg', 0),
  ('30000000-0000-4000-8000-000000000003', '20000000-0000-4000-8000-000000000001/30000000-0000-4000-8000-000000000003/accesorios.svg', 0),
  ('30000000-0000-4000-8000-000000000004', '20000000-0000-4000-8000-000000000001/30000000-0000-4000-8000-000000000004/hogar.svg', 0),
  ('30000000-0000-4000-8000-000000000005', '20000000-0000-4000-8000-000000000001/30000000-0000-4000-8000-000000000005/computacion.svg', 0),
  ('30000000-0000-4000-8000-000000000006', '20000000-0000-4000-8000-000000000001/30000000-0000-4000-8000-000000000006/audio.svg', 0),
  ('30000000-0000-4000-8000-000000000007', '20000000-0000-4000-8000-000000000001/30000000-0000-4000-8000-000000000007/otros.svg', 0)
on conflict (path) do update set position = excluded.position;

update public.products
set status = 'active', updated_at = now()
where id in (
  '30000000-0000-4000-8000-000000000001',
  '30000000-0000-4000-8000-000000000002',
  '30000000-0000-4000-8000-000000000003',
  '30000000-0000-4000-8000-000000000004',
  '30000000-0000-4000-8000-000000000005',
  '30000000-0000-4000-8000-000000000006',
  '30000000-0000-4000-8000-000000000007'
);

-- Un pedido ficticio pagado para recorrer comprobante e interfaz de retiros.
insert into public.orders (id, buyer_id, total_cents, expires_at)
values (
  '40000000-0000-4000-8000-000000000001',
  '10000000-0000-4000-8000-000000000003',
  4000,
  now() + interval '24 hours'
)
on conflict (id) do nothing;

insert into public.order_items (id, order_id, product_id, store_id, sku, title, image_path, qty, unit_price_cents)
values (
  '41000000-0000-4000-8000-000000000001',
  '40000000-0000-4000-8000-000000000001',
  '30000000-0000-4000-8000-000000000007',
  '20000000-0000-4000-8000-000000000001',
  'DEMO-OTROS-001',
  'Set de tazas de cerámica',
  '20000000-0000-4000-8000-000000000001/30000000-0000-4000-8000-000000000007/otros.svg',
  1,
  4000
)
on conflict (id) do nothing;

insert into public.payments (id, order_id, bank_qr_id, amount_cents, status, description)
values (
  '42000000-0000-4000-8000-000000000001',
  '40000000-0000-4000-8000-000000000001',
  'DEMO-QR-0001',
  4000,
  'pending',
  'Pago ficticio de demostración local'
)
on conflict (id) do nothing;

select public.confirm_payment(
  '40000000-0000-4000-8000-000000000001',
  'DEMO-QR-0001',
  4000,
  'Camila Compradora',
  '001',
  '****0003',
  now(),
  '{"demo":true}'::jsonb
);

-- Mantiene el stock de muestra estable al volver a cargar el seed.
update public.products set stock = 1
where id = '30000000-0000-4000-8000-000000000007';

commit;
