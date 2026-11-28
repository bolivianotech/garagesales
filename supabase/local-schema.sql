


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE SCHEMA IF NOT EXISTS "public";


ALTER SCHEMA "public" OWNER TO "pg_database_owner";


COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE TYPE "public"."order_status" AS ENUM (
    'pending',
    'paid',
    'expired',
    'cancelled',
    'review'
);


ALTER TYPE "public"."order_status" OWNER TO "postgres";


CREATE TYPE "public"."payment_status" AS ENUM (
    'pending',
    'paid',
    'review',
    'cancelled'
);


ALTER TYPE "public"."payment_status" OWNER TO "postgres";


CREATE TYPE "public"."pickup_status" AS ENUM (
    'ready',
    'delivered'
);


ALTER TYPE "public"."pickup_status" OWNER TO "postgres";


CREATE TYPE "public"."product_status" AS ENUM (
    'draft',
    'active',
    'paused',
    'sold_out'
);


ALTER TYPE "public"."product_status" OWNER TO "postgres";


CREATE TYPE "public"."store_status" AS ENUM (
    'pending',
    'approved',
    'rejected',
    'suspended'
);


ALTER TYPE "public"."store_status" OWNER TO "postgres";


CREATE TYPE "public"."user_role" AS ENUM (
    'buyer',
    'seller',
    'admin',
    'finance_admin'
);


ALTER TYPE "public"."user_role" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_payments_report"("p_from" "date" DEFAULT NULL::"date", "p_to" "date" DEFAULT NULL::"date") RETURNS TABLE("order_code" "text", "order_status" "public"."order_status", "buyer_name" "text", "payer_name" "text", "payer_bank_code" "text", "payer_bank_name" "text", "amount_cents" integer, "paid_at" timestamp with time zone, "receipt_token" "uuid", "review_reason" "text")
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
#variable_conflict use_column
begin
  if not public.is_staff() then
    raise exception 'Solo el personal puede ver este reporte.' using errcode = '42501';
  end if;
  return query
  select o.short_code, o.status, b.name, pay.sender_name, pay.sender_bank_code,
         (select c.name from public.bank_catalog c where c.code = pay.sender_bank_code),
         o.total_cents, coalesce(o.paid_at, pay.paid_at), o.receipt_token, o.review_reason
    from public.orders o
    join public.profiles b on b.id = o.buyer_id
    left join public.payments pay on pay.order_id = o.id and pay.status in ('paid', 'review')
   where o.status in ('paid', 'review')
     and (p_from is null or coalesce(o.paid_at, pay.paid_at) >= p_from)
     and (p_to is null or coalesce(o.paid_at, pay.paid_at) < p_to + 1)
   order by coalesce(o.paid_at, pay.paid_at) desc;
end $$;


ALTER FUNCTION "public"."admin_payments_report"("p_from" "date", "p_to" "date") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_review_store"("p_store_id" "uuid", "p_decision" "public"."store_status", "p_reason" "text" DEFAULT NULL::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare s public.stores; old_row jsonb;
begin
  if not public.is_admin() then
    raise exception 'Solo el administrador puede revisar tiendas.' using errcode = '42501';
  end if;
  perform public.require_mfa_if_enabled();
  if p_decision not in ('approved', 'rejected', 'suspended') then
    raise exception 'Decisión inválida.';
  end if;
  select * into s from public.stores where id = p_store_id for update;
  if not found then raise exception 'Tienda no encontrada.'; end if;
  old_row := to_jsonb(s);

  perform set_config('app.allow_store_review', 'on', true);
  update public.stores
     set status = p_decision, review_reason = p_reason, reviewed_by = auth.uid(), reviewed_at = now()
   where id = p_store_id;

  perform set_config('app.allow_role_change', 'on', true);
  if p_decision = 'approved' then
    update public.profiles set role = 'seller' where id = s.owner_id and role = 'buyer';
  elsif p_decision in ('rejected', 'suspended') then
    update public.profiles set role = 'buyer' where id = s.owner_id and role = 'seller';
  end if;

  perform public.audit_write('store.' || p_decision::text, 'stores', p_store_id::text,
                             old_row, (select to_jsonb(x) from public.stores x where x.id = p_store_id), p_reason);
end $$;


ALTER FUNCTION "public"."admin_review_store"("p_store_id" "uuid", "p_decision" "public"."store_status", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_set_product_hidden"("p_product_id" "uuid", "p_hidden" boolean, "p_reason" "text" DEFAULT NULL::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare old_row jsonb;
begin
  if not public.is_admin() then
    raise exception 'Solo el administrador puede moderar productos.' using errcode = '42501';
  end if;
  perform public.require_mfa_if_enabled();
  select to_jsonb(p) into old_row from public.products p where id = p_product_id;
  if old_row is null then raise exception 'Producto no encontrado.'; end if;
  perform set_config('app.allow_product_hide', 'on', true);
  update public.products set hidden = p_hidden where id = p_product_id;
  perform public.audit_write(case when p_hidden then 'product.hide' else 'product.unhide' end, 'products',
                             p_product_id::text, old_row,
                             (select to_jsonb(p) from public.products p where id = p_product_id), p_reason);
end $$;


ALTER FUNCTION "public"."admin_set_product_hidden"("p_product_id" "uuid", "p_hidden" boolean, "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_set_user_suspended"("p_user_id" "uuid", "p_suspended" boolean, "p_reason" "text" DEFAULT NULL::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare old_row jsonb;
begin
  if not public.is_admin() then
    raise exception 'Solo el administrador puede suspender usuarios.' using errcode = '42501';
  end if;
  perform public.require_mfa_if_enabled();
  select to_jsonb(p) into old_row from public.profiles p where id = p_user_id;
  perform set_config('app.allow_role_change', 'on', true);
  update public.profiles set suspended = p_suspended where id = p_user_id;
  perform public.audit_write(case when p_suspended then 'user.suspend' else 'user.unsuspend' end,
                             'profiles', p_user_id::text, old_row,
                             (select to_jsonb(p) from public.profiles p where id = p_user_id), p_reason);
end $$;


ALTER FUNCTION "public"."admin_set_user_suspended"("p_user_id" "uuid", "p_suspended" boolean, "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."app_role"() RETURNS "public"."user_role"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select role from public.profiles where id = auth.uid() and not suspended
$$;


ALTER FUNCTION "public"."app_role"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."audit_chain_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare last_hash text;
begin
  perform pg_advisory_xact_lock(7001);
  select hash into last_hash from public.audit_log order by id desc limit 1;
  new.prev_hash := coalesce(last_hash, '');
  new.at := now();
  new.hash := public.audit_compute_hash(new);
  return new;
end $$;


ALTER FUNCTION "public"."audit_chain_insert"() OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."audit_log" (
    "id" bigint NOT NULL,
    "at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "actor_id" "uuid",
    "actor_role" "text",
    "action" "text" NOT NULL,
    "entity" "text" NOT NULL,
    "entity_id" "text",
    "before" "jsonb",
    "after" "jsonb",
    "reason" "text",
    "prev_hash" "text" DEFAULT ''::"text" NOT NULL,
    "hash" "text" DEFAULT ''::"text" NOT NULL
);


ALTER TABLE "public"."audit_log" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."audit_compute_hash"("r" "public"."audit_log") RETURNS "text"
    LANGUAGE "sql" IMMUTABLE
    AS $$
  select encode(extensions.digest(
    concat_ws('|', r.id, r.at, coalesce(r.actor_id::text, ''), coalesce(r.actor_role, ''),
              r.action, r.entity, coalesce(r.entity_id, ''), coalesce(r.before::text, ''),
              coalesce(r.after::text, ''), coalesce(r.reason, ''), r.prev_hash),
    'sha256'), 'hex')
$$;


ALTER FUNCTION "public"."audit_compute_hash"("r" "public"."audit_log") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."audit_settings_change"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  new.updated_at := now();
  perform public.audit_write('settings.update', 'settings', new.key, to_jsonb(old), to_jsonb(new), null);
  return new;
end $$;


ALTER FUNCTION "public"."audit_settings_change"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."audit_write"("p_action" "text", "p_entity" "text", "p_entity_id" "text", "p_before" "jsonb", "p_after" "jsonb", "p_reason" "text" DEFAULT NULL::"text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  insert into public.audit_log (actor_id, actor_role, action, entity, entity_id, before, after, reason)
  values (auth.uid(), public.app_role()::text, p_action, p_entity, p_entity_id, p_before, p_after, p_reason);
end $$;


ALTER FUNCTION "public"."audit_write"("p_action" "text", "p_entity" "text", "p_entity_id" "text", "p_before" "jsonb", "p_after" "jsonb", "p_reason" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."bootstrap_staff_role"("p_email" "text", "p_role" "public"."user_role") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare uid uuid;
begin
  if p_role not in ('admin', 'finance_admin') then raise exception 'Rol inválido.'; end if;
  select id into uid from auth.users where lower(email) = lower(p_email);
  if uid is null then raise exception 'No existe un usuario con ese correo.'; end if;
  perform set_config('app.allow_role_change', 'on', true);
  update public.profiles set role = p_role where id = uid;
  insert into public.audit_log (actor_id, actor_role, action, entity, entity_id, after, reason)
  values (null, 'system', 'staff.bootstrap', 'profiles', uid::text, jsonb_build_object('role', p_role), 'bootstrap');
end $$;


ALTER FUNCTION "public"."bootstrap_staff_role"("p_email" "text", "p_role" "public"."user_role") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."claim_payment_check"("p_order_id" "uuid", "p_min_seconds" integer DEFAULT 3) RETURNS TABLE("payment_id" "uuid", "order_id" "uuid", "bank_qr_id" "text", "amount_cents" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
#variable_conflict use_column
begin
  return query
  with c as (
    select p.id
      from public.payments p join public.orders o on o.id = p.order_id
     where p.order_id = p_order_id and p.status = 'pending' and o.status = 'pending'
       and (p.last_checked_at is null or p.last_checked_at < now() - make_interval(secs => greatest(p_min_seconds, 0)))
     order by p.created_at desc
     limit 1
       for update of p skip locked
  )
  update public.payments p set last_checked_at = now()
    from c where p.id = c.id
  returning p.id, p.order_id, p.bank_qr_id, p.amount_cents;
end $$;


ALTER FUNCTION "public"."claim_payment_check"("p_order_id" "uuid", "p_min_seconds" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."confirm_payment"("p_order_id" "uuid", "p_bank_qr_id" "text", "p_amount_cents" integer, "p_sender_name" "text" DEFAULT NULL::"text", "p_sender_bank_code" "text" DEFAULT NULL::"text", "p_sender_account" "text" DEFAULT NULL::"text", "p_paid_at" timestamp with time zone DEFAULT NULL::timestamp with time zone, "p_raw" "jsonb" DEFAULT NULL::"jsonb") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  o public.orders;
  pay public.payments;
  it record;
  prod public.products;
  reason text;
begin
  select * into o from public.orders where id = p_order_id for update;
  if not found then raise exception 'Pedido no encontrado.'; end if;
  select * into pay from public.payments where bank_qr_id = p_bank_qr_id and order_id = p_order_id for update;
  if not found then raise exception 'El QR no corresponde al pedido.'; end if;

  if pay.status = 'paid' then return 'already_paid'; end if;
  if pay.status = 'review' then return 'review'; end if;

  if o.status = 'paid' then
    reason := 'El pedido ya estaba pagado (posible pago duplicado).';
  elsif p_amount_cents <> o.total_cents then
    reason := 'El monto pagado no coincide con el total del pedido.';
  else
    -- Bloqueo ordenado de productos y verificación de stock (gana quien paga primero)
    for it in
      select product_id, sum(qty)::integer as qty from public.order_items
       where order_id = o.id group by product_id order by product_id
    loop
      select * into prod from public.products where id = it.product_id for update;
      if not found or prod.hidden then
        reason := 'Un producto ya no está disponible.'; exit;
      end if;
      if not exists (select 1 from public.stores s where s.id = prod.store_id and s.status = 'approved') then
        reason := 'La tienda ya no está disponible.'; exit;
      end if;
      if prod.stock < it.qty then
        reason := 'Sin stock suficiente: ' || prod.title; exit;
      end if;
    end loop;
  end if;

  if reason is not null then
    update public.orders set status = 'review', review_reason = reason where id = o.id;
    update public.payments
       set status = 'review', sender_name = p_sender_name, sender_bank_code = p_sender_bank_code,
           sender_account_masked = p_sender_account, paid_at = coalesce(p_paid_at, now()), raw_response = p_raw
     where id = pay.id;
    perform public.audit_write('payment.review', 'orders', o.id::text, to_jsonb(o),
                               jsonb_build_object('payment', p_bank_qr_id, 'amount_cents', p_amount_cents), reason);
    return 'review';
  end if;

  for it in
    select product_id, sum(qty)::integer as qty from public.order_items
     where order_id = o.id group by product_id order by product_id
  loop
    update public.products set stock = stock - it.qty where id = it.product_id;
  end loop;

  update public.orders set status = 'paid', paid_at = coalesce(p_paid_at, now()), review_reason = null where id = o.id;
  update public.payments
     set status = 'paid', sender_name = p_sender_name, sender_bank_code = p_sender_bank_code,
         sender_account_masked = p_sender_account, paid_at = coalesce(p_paid_at, now()), raw_response = p_raw
   where id = pay.id;

  insert into public.pickups (order_id, store_id, buyer_id, pickup_code)
  select o.id, s.store_id, o.buyer_id, public.gen_pickup_code()
    from (select distinct store_id from public.order_items where order_id = o.id) s;

  perform public.audit_write('payment.paid', 'orders', o.id::text, null,
                             jsonb_build_object('payment', p_bank_qr_id, 'amount_cents', p_amount_cents), null);
  return 'paid';
end $$;


ALTER FUNCTION "public"."confirm_payment"("p_order_id" "uuid", "p_bank_qr_id" "text", "p_amount_cents" integer, "p_sender_name" "text", "p_sender_bank_code" "text", "p_sender_account" "text", "p_paid_at" timestamp with time zone, "p_raw" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_order"("p_items" "jsonb") RETURNS TABLE("new_order_id" "uuid", "new_short_code" "text", "new_total_cents" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
#variable_conflict use_column
declare
  uid uuid := auth.uid();
  prof public.profiles;
  r record;
  prod public.products;
  st public.stores;
  total integer := 0;
  oid uuid;
  code text;
  hours integer;
begin
  if uid is null then
    raise exception 'Debes ingresar para comprar.' using errcode = '42501';
  end if;
  select * into prof from public.profiles where id = uid;
  if not found or prof.suspended then
    raise exception 'Tu cuenta no puede comprar.' using errcode = '42501';
  end if;
  if char_length(btrim(prof.name)) < 2 or char_length(btrim(prof.phone)) < 7 then
    raise exception 'Completa tu nombre y teléfono en Mi cuenta para comprar.' using errcode = '23514';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0
     or jsonb_array_length(p_items) > 30 then
    raise exception 'El carrito está vacío o es demasiado grande.' using errcode = '23514';
  end if;

  select coalesce((select (value #>> '{}')::integer from public.settings where key = 'order_valid_hours'), 24)
    into hours;

  -- Validación y total con precios de la base (el cliente no decide el precio)
  for r in
    select (e ->> 'product_id')::uuid as pid, sum((e ->> 'qty')::integer)::integer as qty
      from jsonb_array_elements(p_items) e
     group by 1
     order by 1
  loop
    if r.qty is null or r.qty < 1 or r.qty > 50 then
      raise exception 'Cantidad inválida.' using errcode = '23514';
    end if;
    select * into prod from public.products where id = r.pid;
    if not found or prod.status <> 'active' or prod.hidden then
      raise exception 'Un producto del carrito ya no está disponible.' using errcode = '23514';
    end if;
    select * into st from public.stores where id = prod.store_id;
    if st.status <> 'approved' then
      raise exception 'Un producto del carrito ya no está disponible.' using errcode = '23514';
    end if;
    if st.owner_id = uid then
      raise exception 'No puedes comprar tus propios productos.' using errcode = '23514';
    end if;
    if prod.stock < r.qty then
      raise exception 'No hay stock suficiente de "%".', prod.title using errcode = '23514';
    end if;
    total := total + prod.price_cents * r.qty;
  end loop;

  insert into public.orders (buyer_id, total_cents, expires_at)
  values (uid, total, now() + make_interval(hours => hours))
  returning id, short_code into oid, code;

  insert into public.order_items (order_id, product_id, store_id, sku, title, image_path, qty, unit_price_cents)
  select oid, p.id, p.store_id, p.sku, p.title,
         (select i.path from public.product_images i where i.product_id = p.id order by i.position, i.created_at limit 1),
         q.qty, p.price_cents
    from (select (e ->> 'product_id')::uuid as pid, sum((e ->> 'qty')::integer)::integer as qty
            from jsonb_array_elements(p_items) e group by 1) q
    join public.products p on p.id = q.pid;

  return query select oid, code, total;
end $$;


ALTER FUNCTION "public"."create_order"("p_items" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."expire_pending_orders"() RETURNS TABLE("expired_order_id" "uuid", "expired_bank_qr_id" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  return query
  with ex as (
    update public.orders set status = 'expired'
     where status = 'pending' and expires_at < now()
    returning id
  ), px as (
    update public.payments p set status = 'cancelled'
      from ex where p.order_id = ex.id and p.status = 'pending'
    returning p.order_id, p.bank_qr_id
  )
  select ex.id, px.bank_qr_id from ex left join px on px.order_id = ex.id;
end $$;


ALTER FUNCTION "public"."expire_pending_orders"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."forbid_mutation"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  raise exception 'La tabla % es inmutable (%).', tg_table_name, tg_op using errcode = '42501';
end $$;


ALTER FUNCTION "public"."forbid_mutation"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."gen_pickup_code"() RETURNS "text"
    LANGUAGE "sql"
    SET "search_path" TO 'public', 'extensions'
    AS $$
  select string_agg(substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + (get_byte(b, i) % 31), 1), '' order by i)
  from (select gen_random_bytes(6) as b) x, generate_series(0, 5) i
$$;


ALTER FUNCTION "public"."gen_pickup_code"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_order_payment"("p_order_id" "uuid") RETURNS TABLE("qr_image" "text", "amount_cents" integer, "due_date" "date", "payment_status" "public"."payment_status", "bank_qr_id" "text")
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select p.qr_image, p.amount_cents, p.due_date, p.status, p.bank_qr_id
    from public.payments p join public.orders o on o.id = p.order_id
   where p.order_id = p_order_id and (o.buyer_id = auth.uid() or public.is_staff())
   order by p.created_at desc limit 1
$$;


ALTER FUNCTION "public"."get_order_payment"("p_order_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_receipt"("p_token" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare o public.orders; pay public.payments; buyer public.profiles; result jsonb;
begin
  select * into o from public.orders where receipt_token = p_token and status = 'paid';
  if not found then return null; end if;
  select * into pay from public.payments where order_id = o.id and status = 'paid' order by paid_at desc limit 1;
  select * into buyer from public.profiles where id = o.buyer_id;
  select jsonb_build_object(
    'code', o.short_code,
    'paid_at', o.paid_at,
    'total_cents', o.total_cents,
    'buyer_name', buyer.name,
    'payer', jsonb_build_object(
      'name', pay.sender_name,
      'bank_code', pay.sender_bank_code,
      'bank_name', (select c.name from public.bank_catalog c where c.code = pay.sender_bank_code),
      'account', pay.sender_account_masked),
    'stores', coalesce((
      select jsonb_agg(jsonb_build_object(
        'store_name', s.name,
        'pickup_info', s.pickup_info,
        'pickup_code', pk.pickup_code,
        'pickup_status', pk.status,
        'items', (select jsonb_agg(jsonb_build_object(
                    'sku', i.sku, 'title', i.title, 'qty', i.qty, 'unit_price_cents', i.unit_price_cents,
                    'image_path', i.image_path) order by i.title)
                   from public.order_items i where i.order_id = o.id and i.store_id = s.id)
      ) order by s.name)
      from public.pickups pk join public.stores s on s.id = pk.store_id
      where pk.order_id = o.id), '[]'::jsonb)
  ) into result;
  return result;
end $$;


ALTER FUNCTION "public"."get_receipt"("p_token" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."guard_profile_update"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if (new.role is distinct from old.role or new.suspended is distinct from old.suspended)
     and coalesce(current_setting('app.allow_role_change', true), '') <> 'on' then
    raise exception 'No puedes cambiar rol ni suspensión.' using errcode = '42501';
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."guard_profile_update"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."guard_store_update"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if (new.status is distinct from old.status or new.owner_id is distinct from old.owner_id
      or new.reviewed_by is distinct from old.reviewed_by)
     and coalesce(current_setting('app.allow_store_review', true), '') <> 'on' then
    raise exception 'El estado de la tienda lo cambia solo el administrador.' using errcode = '42501';
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."guard_store_update"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."handle_new_user"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  insert into public.profiles (id, name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'name', ''));
  return new;
end $$;


ALTER FUNCTION "public"."handle_new_user"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_admin"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(public.app_role() = 'admin', false)
$$;


ALTER FUNCTION "public"."is_admin"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_finance_admin"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(public.app_role() = 'finance_admin', false)
$$;


ALTER FUNCTION "public"."is_finance_admin"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_staff"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select coalesce(public.app_role() in ('admin', 'finance_admin'), false)
$$;


ALTER FUNCTION "public"."is_staff"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."mark_pickup_delivered"("p_pickup_id" "uuid", "p_code" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare pk public.pickups;
begin
  select * into pk from public.pickups
   where id = p_pickup_id
     and store_id = (select s.id from public.stores s where s.owner_id = auth.uid())
   for update;
  if not found then raise exception 'Retiro no encontrado.' using errcode = '42501'; end if;
  if pk.status = 'delivered' then raise exception 'Este retiro ya fue entregado.' using errcode = '23514'; end if;
  if upper(btrim(coalesce(p_code, ''))) <> pk.pickup_code then
    raise exception 'El código de retiro no coincide.' using errcode = '23514';
  end if;
  update public.pickups set status = 'delivered', delivered_at = now(), delivered_by = auth.uid() where id = pk.id;
  perform public.audit_write('pickup.delivered', 'pickups', pk.id::text, to_jsonb(pk), null, null);
end $$;


ALTER FUNCTION "public"."mark_pickup_delivered"("p_pickup_id" "uuid", "p_code" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."payments_by_qr"("p_qr_ids" "text"[]) RETURNS TABLE("payment_id" "uuid", "order_id" "uuid", "bank_qr_id" "text", "amount_cents" integer)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select p.id, p.order_id, p.bank_qr_id, p.amount_cents
    from public.payments p join public.orders o on o.id = p.order_id
   where p.bank_qr_id = any (coalesce(p_qr_ids, '{}'))
     and p.status in ('pending', 'cancelled')
     and (o.status in ('pending', 'review') or (o.status = 'expired' and o.expires_at > now() - interval '48 hours'))
$$;


ALTER FUNCTION "public"."payments_by_qr"("p_qr_ids" "text"[]) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."payments_to_check"("p_limit" integer DEFAULT 40, "p_min_age_seconds" integer DEFAULT 20, "p_recent_minutes" integer DEFAULT 20) RETURNS TABLE("payment_id" "uuid", "order_id" "uuid", "bank_qr_id" "text", "amount_cents" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
#variable_conflict use_column
begin
  return query
  with c as (
    select p.id
      from public.payments p join public.orders o on o.id = p.order_id
     where p.status = 'pending' and o.status = 'pending'
       and p.created_at > now() - make_interval(mins => greatest(p_recent_minutes, 1))
       and (p.last_checked_at is null or p.last_checked_at < now() - make_interval(secs => greatest(p_min_age_seconds, 0)))
     order by p.last_checked_at nulls first, p.created_at
     limit greatest(least(p_limit, 200), 1)
       for update of p skip locked
  )
  update public.payments p set last_checked_at = now()
    from c where p.id = c.id
  returning p.id, p.order_id, p.bank_qr_id, p.amount_cents;
end $$;


ALTER FUNCTION "public"."payments_to_check"("p_limit" integer, "p_min_age_seconds" integer, "p_recent_minutes" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."product_images_before_delete"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare p public.products;
begin
  select * into p from public.products where id = old.product_id;
  if found and p.status in ('active', 'sold_out')
     and (select count(*) from public.product_images where product_id = old.product_id) <= 1 then
    raise exception 'Un producto publicado necesita al menos una foto. Páusalo primero.' using errcode = '23514';
  end if;
  return old;
end $$;


ALTER FUNCTION "public"."product_images_before_delete"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."product_images_before_insert"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare p public.products;
begin
  select * into p from public.products where id = new.product_id;
  if not found then raise exception 'Producto no encontrado.'; end if;
  if split_part(new.path, '/', 1) <> p.store_id::text or split_part(new.path, '/', 2) <> p.id::text then
    raise exception 'La ruta de la foto no corresponde al producto.' using errcode = '23514';
  end if;
  if (select count(*) from public.product_images where product_id = new.product_id) >= 5 then
    raise exception 'Máximo 5 fotos por producto.' using errcode = '23514';
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."product_images_before_insert"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."products_before_write"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare img_count integer;
begin
  new.updated_at := now();

  if tg_op = 'INSERT' then
    if new.status <> 'draft' then
      raise exception 'Un producto nuevo empieza como borrador.' using errcode = '23514';
    end if;
    if new.hidden and coalesce(current_setting('app.allow_product_hide', true), '') <> 'on' then
      raise exception 'Solo el administrador puede ocultar productos.' using errcode = '42501';
    end if;
  else
    if new.store_id is distinct from old.store_id then
      raise exception 'No se puede cambiar la tienda de un producto.' using errcode = '42501';
    end if;
    if new.hidden is distinct from old.hidden
       and coalesce(current_setting('app.allow_product_hide', true), '') <> 'on' then
      raise exception 'Solo el administrador puede ocultar productos.' using errcode = '42501';
    end if;
  end if;

  -- FR-012: agotado automático / reactivación automática
  if new.status = 'active' and new.stock = 0 then
    new.status := 'sold_out';
  elsif new.status = 'sold_out' and new.stock > 0 then
    new.status := 'active';
  end if;

  -- Publicar exige tienda aprobada, precio > 0 y al menos una foto (FR-010)
  if new.status in ('active', 'sold_out') then
    if new.price_cents <= 0 then
      raise exception 'El precio debe ser mayor a 0 para publicar.' using errcode = '23514';
    end if;
    if tg_op = 'UPDATE' then
      select count(*) into img_count from public.product_images where product_id = new.id;
      if img_count < 1 then
        raise exception 'Agrega al menos una foto para publicar.' using errcode = '23514';
      end if;
    end if;
    if not exists (select 1 from public.stores s where s.id = new.store_id and s.status = 'approved') then
      raise exception 'Tu tienda debe estar aprobada para publicar.' using errcode = '42501';
    end if;
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."products_before_write"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."register_payment_qr"("p_order_id" "uuid", "p_bank_qr_id" "text", "p_amount_cents" integer, "p_qr_image" "text", "p_due_date" "date", "p_description" "text") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare o public.orders;
begin
  select * into o from public.orders where id = p_order_id for update;
  if not found then raise exception 'Pedido no encontrado.'; end if;
  if o.status <> 'pending' then raise exception 'El pedido no está pendiente de pago.'; end if;
  if o.total_cents <> p_amount_cents then raise exception 'El monto del QR no coincide con el pedido.'; end if;
  insert into public.payments (order_id, bank_qr_id, amount_cents, qr_image, due_date, description)
  values (p_order_id, p_bank_qr_id, p_amount_cents, p_qr_image, p_due_date, p_description);
end $$;


ALTER FUNCTION "public"."register_payment_qr"("p_order_id" "uuid", "p_bank_qr_id" "text", "p_amount_cents" integer, "p_qr_image" "text", "p_due_date" "date", "p_description" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."require_mfa_if_enabled"() RETURNS "void"
    LANGUAGE "plpgsql" STABLE
    AS $$
begin
  if (select value = 'true'::jsonb from public.settings where key = 'require_admin_mfa')
     and coalesce(auth.jwt() ->> 'aal', 'aal1') <> 'aal2' then
    raise exception 'Se requiere verificación en dos pasos (2FA).' using errcode = '42501';
  end if;
end $$;


ALTER FUNCTION "public"."require_mfa_if_enabled"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."seller_pickups"("p_status" "public"."pickup_status" DEFAULT NULL::"public"."pickup_status") RETURNS TABLE("pickup_id" "uuid", "order_code" "text", "buyer_name" "text", "buyer_phone" "text", "payer_name" "text", "payer_bank_code" "text", "paid_at" timestamp with time zone, "pickup_status" "public"."pickup_status", "delivered_at" timestamp with time zone, "items" "jsonb")
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
#variable_conflict use_column
begin
  return query
  select pk.id, o.short_code, b.name, b.phone, pay.sender_name, pay.sender_bank_code, o.paid_at,
         pk.status, pk.delivered_at,
         (select jsonb_agg(jsonb_build_object('sku', i.sku, 'title', i.title, 'qty', i.qty,
                  'unit_price_cents', i.unit_price_cents, 'image_path', i.image_path) order by i.title)
            from public.order_items i where i.order_id = o.id and i.store_id = pk.store_id)
    from public.pickups pk
    join public.orders o on o.id = pk.order_id
    join public.profiles b on b.id = pk.buyer_id
    left join public.payments pay on pay.order_id = o.id and pay.status = 'paid'
   where pk.store_id = (select s.id from public.stores s where s.owner_id = auth.uid())
     and (p_status is null or pk.status = p_status)
   order by o.paid_at desc;
end $$;


ALTER FUNCTION "public"."seller_pickups"("p_status" "public"."pickup_status") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."setup_payment_cron"("p_project_url" "text", "p_cron_secret" "text") RETURNS "text"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $_$
declare base text := regexp_replace(coalesce(p_project_url, ''), '/+$', '');
begin
  if base !~ '^https://[a-z0-9-]+\.supabase\.co$' then raise exception 'La URL debe ser https://<ref>.supabase.co'; end if;
  if char_length(coalesce(p_cron_secret, '')) < 16 then raise exception 'El secreto es demasiado corto'; end if;

  -- Vault: guarda el secreto y la URL cifrados (se reemplazan si ya existían)
  delete from vault.secrets where name in ('cobro_cron_secret', 'cobro_project_url');
  perform vault.create_secret(p_cron_secret, 'cobro_cron_secret');
  perform vault.create_secret(base, 'cobro_project_url');

  perform cron.unschedule(jobname) from cron.job where jobname in ('cobro-check-payments', 'cobro-expire-orders');
  perform cron.schedule('cobro-check-payments', '* * * * *', $job$
    select net.http_post(
      url := (select decrypted_secret from vault.decrypted_secrets where name = 'cobro_project_url') || '/functions/v1/check-payments',
      headers := jsonb_build_object('x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cobro_cron_secret'), 'Content-Type', 'application/json'),
      body := '{}'::jsonb, timeout_milliseconds := 50000) $job$);
  perform cron.schedule('cobro-expire-orders', '* * * * *', $job$
    select net.http_post(
      url := (select decrypted_secret from vault.decrypted_secrets where name = 'cobro_project_url') || '/functions/v1/expire-orders',
      headers := jsonb_build_object('x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cobro_cron_secret'), 'Content-Type', 'application/json'),
      body := '{}'::jsonb, timeout_milliseconds := 50000) $job$);
  return 'Programado: check-payments y expire-orders cada minuto';
end $_$;


ALTER FUNCTION "public"."setup_payment_cron"("p_project_url" "text", "p_cron_secret" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."verify_audit_chain"() RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare r public.audit_log; expected_prev text := '';
begin
  for r in select * from public.audit_log order by id loop
    if r.prev_hash <> expected_prev or r.hash <> public.audit_compute_hash(r) then
      return r.id;
    end if;
    expected_prev := r.hash;
  end loop;
  return null;
end $$;


ALTER FUNCTION "public"."verify_audit_chain"() OWNER TO "postgres";


ALTER TABLE "public"."audit_log" ALTER COLUMN "id" ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME "public"."audit_log_id_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);



CREATE TABLE IF NOT EXISTS "public"."bank_catalog" (
    "code" "text" NOT NULL,
    "name" "text" NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."bank_catalog" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."order_code_seq"
    START WITH 1000
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."order_code_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."order_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "order_id" "uuid" NOT NULL,
    "product_id" "uuid" NOT NULL,
    "store_id" "uuid" NOT NULL,
    "sku" "text" NOT NULL,
    "title" "text" NOT NULL,
    "image_path" "text",
    "qty" integer NOT NULL,
    "unit_price_cents" integer NOT NULL,
    CONSTRAINT "order_items_qty_check" CHECK ((("qty" >= 1) AND ("qty" <= 50))),
    CONSTRAINT "order_items_unit_price_cents_check" CHECK (("unit_price_cents" > 0))
);


ALTER TABLE "public"."order_items" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."orders" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "short_code" "text" DEFAULT ('P-'::"text" || "lpad"(("nextval"('"public"."order_code_seq"'::"regclass"))::"text", 6, '0'::"text")) NOT NULL,
    "buyer_id" "uuid" NOT NULL,
    "status" "public"."order_status" DEFAULT 'pending'::"public"."order_status" NOT NULL,
    "total_cents" integer NOT NULL,
    "review_reason" "text",
    "receipt_token" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "expires_at" timestamp with time zone NOT NULL,
    "paid_at" timestamp with time zone,
    CONSTRAINT "orders_total_cents_check" CHECK (("total_cents" > 0))
);


ALTER TABLE "public"."orders" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."payments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "order_id" "uuid" NOT NULL,
    "bank_qr_id" "text" NOT NULL,
    "amount_cents" integer NOT NULL,
    "status" "public"."payment_status" DEFAULT 'pending'::"public"."payment_status" NOT NULL,
    "qr_image" "text",
    "due_date" "date",
    "description" "text",
    "sender_name" "text",
    "sender_bank_code" "text",
    "sender_account_masked" "text",
    "paid_at" timestamp with time zone,
    "raw_response" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "last_checked_at" timestamp with time zone,
    CONSTRAINT "payments_amount_cents_check" CHECK (("amount_cents" > 0))
);


ALTER TABLE "public"."payments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."pickups" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "order_id" "uuid" NOT NULL,
    "store_id" "uuid" NOT NULL,
    "buyer_id" "uuid" NOT NULL,
    "pickup_code" "text" NOT NULL,
    "status" "public"."pickup_status" DEFAULT 'ready'::"public"."pickup_status" NOT NULL,
    "ready_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "delivered_at" timestamp with time zone,
    "delivered_by" "uuid"
);


ALTER TABLE "public"."pickups" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."product_images" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "product_id" "uuid" NOT NULL,
    "path" "text" NOT NULL,
    "position" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."product_images" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."product_sku_seq"
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."product_sku_seq" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."products" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "store_id" "uuid" NOT NULL,
    "sku" "text" DEFAULT ('GS-'::"text" || "lpad"(("nextval"('"public"."product_sku_seq"'::"regclass"))::"text", 6, '0'::"text")) NOT NULL,
    "title" "text" NOT NULL,
    "description" "text" DEFAULT ''::"text" NOT NULL,
    "category" "text" DEFAULT 'otros'::"text" NOT NULL,
    "condition" "text" DEFAULT 'used'::"text" NOT NULL,
    "size" "text" DEFAULT ''::"text" NOT NULL,
    "price_cents" integer DEFAULT 0 NOT NULL,
    "stock" integer DEFAULT 1 NOT NULL,
    "status" "public"."product_status" DEFAULT 'draft'::"public"."product_status" NOT NULL,
    "hidden" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "products_category_check" CHECK (("category" = ANY (ARRAY['ropa'::"text", 'calzado'::"text", 'accesorios'::"text", 'electrodomesticos'::"text", 'computacion'::"text", 'tv_audio'::"text", 'otros'::"text"]))),
    CONSTRAINT "products_condition_check" CHECK (("condition" = ANY (ARRAY['new'::"text", 'used'::"text"]))),
    CONSTRAINT "products_description_check" CHECK (("char_length"("description") <= 1000)),
    CONSTRAINT "products_price_cents_check" CHECK ((("price_cents" >= 0) AND ("price_cents" <= 100000000))),
    CONSTRAINT "products_size_check" CHECK (("char_length"("size") <= 20)),
    CONSTRAINT "products_stock_check" CHECK ((("stock" >= 0) AND ("stock" <= 100000))),
    CONSTRAINT "products_title_check" CHECK ((("char_length"("title") >= 2) AND ("char_length"("title") <= 100)))
);


ALTER TABLE "public"."products" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."profiles" (
    "id" "uuid" NOT NULL,
    "name" "text" DEFAULT ''::"text" NOT NULL,
    "phone" "text" DEFAULT ''::"text" NOT NULL,
    "role" "public"."user_role" DEFAULT 'buyer'::"public"."user_role" NOT NULL,
    "suspended" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."settings" (
    "key" "text" NOT NULL,
    "value" "jsonb" NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."settings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."stores" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "owner_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "description" "text" DEFAULT ''::"text" NOT NULL,
    "seller_kind" "text" DEFAULT 'individual'::"text" NOT NULL,
    "pickup_info" "text" DEFAULT ''::"text" NOT NULL,
    "status" "public"."store_status" DEFAULT 'pending'::"public"."store_status" NOT NULL,
    "review_reason" "text",
    "reviewed_by" "uuid",
    "reviewed_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "stores_name_check" CHECK ((("char_length"("name") >= 2) AND ("char_length"("name") <= 80))),
    CONSTRAINT "stores_seller_kind_check" CHECK (("seller_kind" = ANY (ARRAY['individual'::"text", 'tiktok_live'::"text", 'negocio'::"text"])))
);


ALTER TABLE "public"."stores" OWNER TO "postgres";


ALTER TABLE ONLY "public"."audit_log"
    ADD CONSTRAINT "audit_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."bank_catalog"
    ADD CONSTRAINT "bank_catalog_pkey" PRIMARY KEY ("code");



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."orders"
    ADD CONSTRAINT "orders_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."orders"
    ADD CONSTRAINT "orders_receipt_token_key" UNIQUE ("receipt_token");



ALTER TABLE ONLY "public"."orders"
    ADD CONSTRAINT "orders_short_code_key" UNIQUE ("short_code");



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_bank_qr_id_key" UNIQUE ("bank_qr_id");



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."pickups"
    ADD CONSTRAINT "pickups_order_id_store_id_key" UNIQUE ("order_id", "store_id");



ALTER TABLE ONLY "public"."pickups"
    ADD CONSTRAINT "pickups_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."product_images"
    ADD CONSTRAINT "product_images_path_key" UNIQUE ("path");



ALTER TABLE ONLY "public"."product_images"
    ADD CONSTRAINT "product_images_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_sku_key" UNIQUE ("sku");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."settings"
    ADD CONSTRAINT "settings_pkey" PRIMARY KEY ("key");



ALTER TABLE ONLY "public"."stores"
    ADD CONSTRAINT "stores_owner_id_key" UNIQUE ("owner_id");



ALTER TABLE ONLY "public"."stores"
    ADD CONSTRAINT "stores_pkey" PRIMARY KEY ("id");



CREATE INDEX "order_items_order_idx" ON "public"."order_items" USING "btree" ("order_id");



CREATE INDEX "order_items_store_idx" ON "public"."order_items" USING "btree" ("store_id");



CREATE INDEX "orders_buyer_idx" ON "public"."orders" USING "btree" ("buyer_id", "created_at" DESC);



CREATE INDEX "orders_pending_idx" ON "public"."orders" USING "btree" ("expires_at") WHERE ("status" = 'pending'::"public"."order_status");



CREATE INDEX "payments_check_idx" ON "public"."payments" USING "btree" ("status", "last_checked_at");



CREATE INDEX "payments_order_idx" ON "public"."payments" USING "btree" ("order_id");



CREATE INDEX "pickups_store_idx" ON "public"."pickups" USING "btree" ("store_id", "status");



CREATE INDEX "product_images_product_idx" ON "public"."product_images" USING "btree" ("product_id", "position");



CREATE INDEX "products_public_idx" ON "public"."products" USING "btree" ("status", "category", "created_at" DESC) WHERE (("status" = 'active'::"public"."product_status") AND (NOT "hidden"));



CREATE INDEX "products_store_idx" ON "public"."products" USING "btree" ("store_id", "created_at" DESC);



CREATE OR REPLACE TRIGGER "audit_chain" BEFORE INSERT ON "public"."audit_log" FOR EACH ROW EXECUTE FUNCTION "public"."audit_chain_insert"();



CREATE OR REPLACE TRIGGER "audit_no_truncate" BEFORE TRUNCATE ON "public"."audit_log" FOR EACH STATEMENT EXECUTE FUNCTION "public"."forbid_mutation"();



CREATE OR REPLACE TRIGGER "audit_no_update" BEFORE DELETE OR UPDATE ON "public"."audit_log" FOR EACH ROW EXECUTE FUNCTION "public"."forbid_mutation"();



CREATE OR REPLACE TRIGGER "product_images_delete_guard" BEFORE DELETE ON "public"."product_images" FOR EACH ROW EXECUTE FUNCTION "public"."product_images_before_delete"();



CREATE OR REPLACE TRIGGER "product_images_write" BEFORE INSERT ON "public"."product_images" FOR EACH ROW EXECUTE FUNCTION "public"."product_images_before_insert"();



CREATE OR REPLACE TRIGGER "products_write" BEFORE INSERT OR UPDATE ON "public"."products" FOR EACH ROW EXECUTE FUNCTION "public"."products_before_write"();



CREATE OR REPLACE TRIGGER "profiles_guard" BEFORE UPDATE ON "public"."profiles" FOR EACH ROW EXECUTE FUNCTION "public"."guard_profile_update"();



CREATE OR REPLACE TRIGGER "settings_audit" BEFORE UPDATE ON "public"."settings" FOR EACH ROW EXECUTE FUNCTION "public"."audit_settings_change"();



CREATE OR REPLACE TRIGGER "stores_guard" BEFORE UPDATE ON "public"."stores" FOR EACH ROW EXECUTE FUNCTION "public"."guard_store_update"();



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_store_id_fkey" FOREIGN KEY ("store_id") REFERENCES "public"."stores"("id");



ALTER TABLE ONLY "public"."orders"
    ADD CONSTRAINT "orders_buyer_id_fkey" FOREIGN KEY ("buyer_id") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id");



ALTER TABLE ONLY "public"."pickups"
    ADD CONSTRAINT "pickups_buyer_id_fkey" FOREIGN KEY ("buyer_id") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."pickups"
    ADD CONSTRAINT "pickups_delivered_by_fkey" FOREIGN KEY ("delivered_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."pickups"
    ADD CONSTRAINT "pickups_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id");



ALTER TABLE ONLY "public"."pickups"
    ADD CONSTRAINT "pickups_store_id_fkey" FOREIGN KEY ("store_id") REFERENCES "public"."stores"("id");



ALTER TABLE ONLY "public"."product_images"
    ADD CONSTRAINT "product_images_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_store_id_fkey" FOREIGN KEY ("store_id") REFERENCES "public"."stores"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."stores"
    ADD CONSTRAINT "stores_owner_id_fkey" FOREIGN KEY ("owner_id") REFERENCES "public"."profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."stores"
    ADD CONSTRAINT "stores_reviewed_by_fkey" FOREIGN KEY ("reviewed_by") REFERENCES "public"."profiles"("id");



ALTER TABLE "public"."audit_log" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "audit_select" ON "public"."audit_log" FOR SELECT TO "authenticated" USING ("public"."is_staff"());



ALTER TABLE "public"."bank_catalog" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "bank_catalog_select" ON "public"."bank_catalog" FOR SELECT TO "authenticated" USING (true);



CREATE POLICY "bank_catalog_write" ON "public"."bank_catalog" TO "authenticated" USING ("public"."is_admin"()) WITH CHECK ("public"."is_admin"());



ALTER TABLE "public"."order_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "order_items_select" ON "public"."order_items" FOR SELECT TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."orders" "o"
  WHERE (("o"."id" = "order_items"."order_id") AND (("o"."buyer_id" = "auth"."uid"()) OR "public"."is_staff"())))));



ALTER TABLE "public"."orders" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "orders_select" ON "public"."orders" FOR SELECT TO "authenticated" USING ((("buyer_id" = "auth"."uid"()) OR "public"."is_staff"()));



ALTER TABLE "public"."payments" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "payments_select" ON "public"."payments" FOR SELECT TO "authenticated" USING ("public"."is_staff"());



ALTER TABLE "public"."pickups" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "pickups_select" ON "public"."pickups" FOR SELECT TO "authenticated" USING ((("buyer_id" = "auth"."uid"()) OR "public"."is_staff"()));



ALTER TABLE "public"."product_images" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "product_images_delete" ON "public"."product_images" FOR DELETE TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM ("public"."products" "p"
     JOIN "public"."stores" "s" ON (("s"."id" = "p"."store_id")))
  WHERE (("p"."id" = "product_images"."product_id") AND ("s"."owner_id" = "auth"."uid"())))));



CREATE POLICY "product_images_insert" ON "public"."product_images" FOR INSERT TO "authenticated" WITH CHECK ((EXISTS ( SELECT 1
   FROM ("public"."products" "p"
     JOIN "public"."stores" "s" ON (("s"."id" = "p"."store_id")))
  WHERE (("p"."id" = "product_images"."product_id") AND ("s"."owner_id" = "auth"."uid"()) AND ("s"."status" = 'approved'::"public"."store_status")))));



CREATE POLICY "product_images_select" ON "public"."product_images" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."products" "p"
  WHERE ("p"."id" = "product_images"."product_id"))));



ALTER TABLE "public"."products" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "products_delete" ON "public"."products" FOR DELETE TO "authenticated" USING ((("status" = 'draft'::"public"."product_status") AND (EXISTS ( SELECT 1
   FROM "public"."stores" "s"
  WHERE (("s"."id" = "products"."store_id") AND ("s"."owner_id" = "auth"."uid"()))))));



CREATE POLICY "products_insert" ON "public"."products" FOR INSERT TO "authenticated" WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."stores" "s"
  WHERE (("s"."id" = "products"."store_id") AND ("s"."owner_id" = "auth"."uid"()) AND ("s"."status" = 'approved'::"public"."store_status")))));



CREATE POLICY "products_select" ON "public"."products" FOR SELECT USING (((("status" = 'active'::"public"."product_status") AND (NOT "hidden") AND (EXISTS ( SELECT 1
   FROM "public"."stores" "s"
  WHERE (("s"."id" = "products"."store_id") AND ("s"."status" = 'approved'::"public"."store_status"))))) OR (EXISTS ( SELECT 1
   FROM "public"."stores" "s"
  WHERE (("s"."id" = "products"."store_id") AND ("s"."owner_id" = "auth"."uid"())))) OR "public"."is_staff"()));



CREATE POLICY "products_update" ON "public"."products" FOR UPDATE TO "authenticated" USING ((EXISTS ( SELECT 1
   FROM "public"."stores" "s"
  WHERE (("s"."id" = "products"."store_id") AND ("s"."owner_id" = "auth"."uid"()))))) WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."stores" "s"
  WHERE (("s"."id" = "products"."store_id") AND ("s"."owner_id" = "auth"."uid"())))));



ALTER TABLE "public"."profiles" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "profiles_select_own" ON "public"."profiles" FOR SELECT TO "authenticated" USING ((("id" = "auth"."uid"()) OR "public"."is_staff"()));



CREATE POLICY "profiles_update_own" ON "public"."profiles" FOR UPDATE TO "authenticated" USING (("id" = "auth"."uid"())) WITH CHECK (("id" = "auth"."uid"()));



ALTER TABLE "public"."settings" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "settings_select" ON "public"."settings" FOR SELECT TO "authenticated" USING ("public"."is_staff"());



CREATE POLICY "settings_update" ON "public"."settings" FOR UPDATE TO "authenticated" USING ("public"."is_finance_admin"()) WITH CHECK ("public"."is_finance_admin"());



ALTER TABLE "public"."stores" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "stores_insert_own" ON "public"."stores" FOR INSERT TO "authenticated" WITH CHECK ((("owner_id" = "auth"."uid"()) AND ("status" = 'pending'::"public"."store_status") AND (EXISTS ( SELECT 1
   FROM "public"."profiles" "p"
  WHERE (("p"."id" = "auth"."uid"()) AND (NOT "p"."suspended"))))));



CREATE POLICY "stores_select" ON "public"."stores" FOR SELECT USING ((("status" = 'approved'::"public"."store_status") OR ("owner_id" = "auth"."uid"()) OR "public"."is_staff"()));



CREATE POLICY "stores_update_own" ON "public"."stores" FOR UPDATE TO "authenticated" USING (("owner_id" = "auth"."uid"())) WITH CHECK (("owner_id" = "auth"."uid"()));



GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_payments_report"("p_from" "date", "p_to" "date") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_payments_report"("p_from" "date", "p_to" "date") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_payments_report"("p_from" "date", "p_to" "date") TO "service_role";



GRANT ALL ON FUNCTION "public"."admin_review_store"("p_store_id" "uuid", "p_decision" "public"."store_status", "p_reason" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."admin_review_store"("p_store_id" "uuid", "p_decision" "public"."store_status", "p_reason" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_review_store"("p_store_id" "uuid", "p_decision" "public"."store_status", "p_reason" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."admin_set_product_hidden"("p_product_id" "uuid", "p_hidden" boolean, "p_reason" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."admin_set_product_hidden"("p_product_id" "uuid", "p_hidden" boolean, "p_reason" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_set_product_hidden"("p_product_id" "uuid", "p_hidden" boolean, "p_reason" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."admin_set_user_suspended"("p_user_id" "uuid", "p_suspended" boolean, "p_reason" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."admin_set_user_suspended"("p_user_id" "uuid", "p_suspended" boolean, "p_reason" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_set_user_suspended"("p_user_id" "uuid", "p_suspended" boolean, "p_reason" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."app_role"() TO "anon";
GRANT ALL ON FUNCTION "public"."app_role"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."app_role"() TO "service_role";



GRANT ALL ON FUNCTION "public"."audit_chain_insert"() TO "anon";
GRANT ALL ON FUNCTION "public"."audit_chain_insert"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."audit_chain_insert"() TO "service_role";



GRANT ALL ON TABLE "public"."audit_log" TO "service_role";
GRANT SELECT ON TABLE "public"."audit_log" TO "authenticated";



GRANT ALL ON FUNCTION "public"."audit_compute_hash"("r" "public"."audit_log") TO "anon";
GRANT ALL ON FUNCTION "public"."audit_compute_hash"("r" "public"."audit_log") TO "authenticated";
GRANT ALL ON FUNCTION "public"."audit_compute_hash"("r" "public"."audit_log") TO "service_role";



GRANT ALL ON FUNCTION "public"."audit_settings_change"() TO "anon";
GRANT ALL ON FUNCTION "public"."audit_settings_change"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."audit_settings_change"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."audit_write"("p_action" "text", "p_entity" "text", "p_entity_id" "text", "p_before" "jsonb", "p_after" "jsonb", "p_reason" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."audit_write"("p_action" "text", "p_entity" "text", "p_entity_id" "text", "p_before" "jsonb", "p_after" "jsonb", "p_reason" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."bootstrap_staff_role"("p_email" "text", "p_role" "public"."user_role") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."bootstrap_staff_role"("p_email" "text", "p_role" "public"."user_role") TO "service_role";



REVOKE ALL ON FUNCTION "public"."claim_payment_check"("p_order_id" "uuid", "p_min_seconds" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."claim_payment_check"("p_order_id" "uuid", "p_min_seconds" integer) TO "service_role";



REVOKE ALL ON FUNCTION "public"."confirm_payment"("p_order_id" "uuid", "p_bank_qr_id" "text", "p_amount_cents" integer, "p_sender_name" "text", "p_sender_bank_code" "text", "p_sender_account" "text", "p_paid_at" timestamp with time zone, "p_raw" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."confirm_payment"("p_order_id" "uuid", "p_bank_qr_id" "text", "p_amount_cents" integer, "p_sender_name" "text", "p_sender_bank_code" "text", "p_sender_account" "text", "p_paid_at" timestamp with time zone, "p_raw" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_order"("p_items" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_order"("p_items" "jsonb") TO "authenticated";
GRANT ALL ON FUNCTION "public"."create_order"("p_items" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."expire_pending_orders"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."expire_pending_orders"() TO "service_role";



GRANT ALL ON FUNCTION "public"."forbid_mutation"() TO "anon";
GRANT ALL ON FUNCTION "public"."forbid_mutation"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."forbid_mutation"() TO "service_role";



GRANT ALL ON FUNCTION "public"."gen_pickup_code"() TO "anon";
GRANT ALL ON FUNCTION "public"."gen_pickup_code"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."gen_pickup_code"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_order_payment"("p_order_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_order_payment"("p_order_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_order_payment"("p_order_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."get_receipt"("p_token" "uuid") TO "anon";
GRANT ALL ON FUNCTION "public"."get_receipt"("p_token" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_receipt"("p_token" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."guard_profile_update"() TO "anon";
GRANT ALL ON FUNCTION "public"."guard_profile_update"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."guard_profile_update"() TO "service_role";



GRANT ALL ON FUNCTION "public"."guard_store_update"() TO "anon";
GRANT ALL ON FUNCTION "public"."guard_store_update"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."guard_store_update"() TO "service_role";



GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "anon";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."handle_new_user"() TO "service_role";



GRANT ALL ON FUNCTION "public"."is_admin"() TO "anon";
GRANT ALL ON FUNCTION "public"."is_admin"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_admin"() TO "service_role";



GRANT ALL ON FUNCTION "public"."is_finance_admin"() TO "anon";
GRANT ALL ON FUNCTION "public"."is_finance_admin"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_finance_admin"() TO "service_role";



GRANT ALL ON FUNCTION "public"."is_staff"() TO "anon";
GRANT ALL ON FUNCTION "public"."is_staff"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_staff"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."mark_pickup_delivered"("p_pickup_id" "uuid", "p_code" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."mark_pickup_delivered"("p_pickup_id" "uuid", "p_code" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."mark_pickup_delivered"("p_pickup_id" "uuid", "p_code" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."payments_by_qr"("p_qr_ids" "text"[]) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."payments_by_qr"("p_qr_ids" "text"[]) TO "service_role";



REVOKE ALL ON FUNCTION "public"."payments_to_check"("p_limit" integer, "p_min_age_seconds" integer, "p_recent_minutes" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."payments_to_check"("p_limit" integer, "p_min_age_seconds" integer, "p_recent_minutes" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."product_images_before_delete"() TO "anon";
GRANT ALL ON FUNCTION "public"."product_images_before_delete"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."product_images_before_delete"() TO "service_role";



GRANT ALL ON FUNCTION "public"."product_images_before_insert"() TO "anon";
GRANT ALL ON FUNCTION "public"."product_images_before_insert"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."product_images_before_insert"() TO "service_role";



GRANT ALL ON FUNCTION "public"."products_before_write"() TO "anon";
GRANT ALL ON FUNCTION "public"."products_before_write"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."products_before_write"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."register_payment_qr"("p_order_id" "uuid", "p_bank_qr_id" "text", "p_amount_cents" integer, "p_qr_image" "text", "p_due_date" "date", "p_description" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."register_payment_qr"("p_order_id" "uuid", "p_bank_qr_id" "text", "p_amount_cents" integer, "p_qr_image" "text", "p_due_date" "date", "p_description" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."require_mfa_if_enabled"() TO "anon";
GRANT ALL ON FUNCTION "public"."require_mfa_if_enabled"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."require_mfa_if_enabled"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."seller_pickups"("p_status" "public"."pickup_status") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."seller_pickups"("p_status" "public"."pickup_status") TO "authenticated";
GRANT ALL ON FUNCTION "public"."seller_pickups"("p_status" "public"."pickup_status") TO "service_role";



REVOKE ALL ON FUNCTION "public"."setup_payment_cron"("p_project_url" "text", "p_cron_secret" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."setup_payment_cron"("p_project_url" "text", "p_cron_secret" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."verify_audit_chain"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."verify_audit_chain"() TO "service_role";



GRANT ALL ON SEQUENCE "public"."audit_log_id_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."audit_log_id_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."audit_log_id_seq" TO "service_role";



GRANT ALL ON TABLE "public"."bank_catalog" TO "service_role";
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE "public"."bank_catalog" TO "authenticated";



GRANT ALL ON SEQUENCE "public"."order_code_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."order_code_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."order_code_seq" TO "service_role";



GRANT ALL ON TABLE "public"."order_items" TO "anon";
GRANT ALL ON TABLE "public"."order_items" TO "authenticated";
GRANT ALL ON TABLE "public"."order_items" TO "service_role";



GRANT ALL ON TABLE "public"."orders" TO "anon";
GRANT ALL ON TABLE "public"."orders" TO "authenticated";
GRANT ALL ON TABLE "public"."orders" TO "service_role";



GRANT ALL ON TABLE "public"."payments" TO "anon";
GRANT ALL ON TABLE "public"."payments" TO "authenticated";
GRANT ALL ON TABLE "public"."payments" TO "service_role";



GRANT ALL ON TABLE "public"."pickups" TO "anon";
GRANT ALL ON TABLE "public"."pickups" TO "authenticated";
GRANT ALL ON TABLE "public"."pickups" TO "service_role";



GRANT ALL ON TABLE "public"."product_images" TO "anon";
GRANT ALL ON TABLE "public"."product_images" TO "authenticated";
GRANT ALL ON TABLE "public"."product_images" TO "service_role";



GRANT ALL ON SEQUENCE "public"."product_sku_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."product_sku_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."product_sku_seq" TO "service_role";



GRANT ALL ON TABLE "public"."products" TO "anon";
GRANT ALL ON TABLE "public"."products" TO "authenticated";
GRANT ALL ON TABLE "public"."products" TO "service_role";



GRANT ALL ON TABLE "public"."profiles" TO "service_role";
GRANT SELECT,UPDATE ON TABLE "public"."profiles" TO "authenticated";



GRANT ALL ON TABLE "public"."settings" TO "service_role";
GRANT SELECT,UPDATE ON TABLE "public"."settings" TO "authenticated";



GRANT ALL ON TABLE "public"."stores" TO "service_role";
GRANT SELECT ON TABLE "public"."stores" TO "anon";
GRANT SELECT,INSERT,UPDATE ON TABLE "public"."stores" TO "authenticated";



ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";







