/*
# Venta de mostrador: descuenta también el stock de la variante

Hasta ahora el stock por variante (color, talle...) era solo informativo y
la venta de mostrador descontaba únicamente el stock general del producto,
así que una variante vendida seguía figurando disponible.

Ahora cada item puede traer `variant_ids` (array de ids de product_variants,
uno por grupo elegido). Se bloquea cada variante, se controla que alcance el
stock y se descuenta. Items sin `variant_ids` se comportan igual que antes,
así que el código viejo de la pantalla sigue funcionando.
register_fiado_sale llama a esta función, así que el fiado también descuenta.
*/

CREATE OR REPLACE FUNCTION register_counter_sale(
  p_items jsonb,
  p_payment_method text DEFAULT 'efectivo',
  p_customer_name text DEFAULT NULL,
  p_notes text DEFAULT NULL,
  p_discount numeric DEFAULT 0
)
RETURNS orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_order orders;
  v_subtotal numeric(10,2) := 0;
  v_total numeric(10,2) := 0;
  v_item jsonb;
  v_product products%ROWTYPE;
  v_qty int;
  v_variant text;
  v_variant_id text;
  v_var product_variants%ROWTYPE;
  v_final_items jsonb := '[]'::jsonb;
  v_discount numeric(10,2) := GREATEST(COALESCE(p_discount, 0), 0);
  v_max_discount numeric(10,2);
  v_method text := COALESCE(NULLIF(TRIM(p_payment_method), ''), 'efectivo');
  v_surcharge_percent numeric;
  v_surcharge numeric(10,2) := 0;
BEGIN
  IF p_items IS NULL OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'La venta no tiene productos';
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    v_qty := COALESCE((v_item->>'quantity')::int, 0);

    IF v_qty <= 0 THEN
      RAISE EXCEPTION 'Cantidad inválida para un producto';
    END IF;

    -- Texto descriptivo de la variante elegida (solo informativo).
    v_variant := NULLIF(left(btrim(COALESCE(v_item->>'variant', '')), 120), '');

    SELECT * INTO v_product
    FROM products
    WHERE id = (v_item->>'product_id')::uuid
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Uno de los productos ya no existe';
    END IF;

    IF v_product.stock < v_qty THEN
      RAISE EXCEPTION 'Stock insuficiente para "%": quedan % unidades', v_product.name, v_product.stock;
    END IF;

    UPDATE products SET stock = stock - v_qty WHERE id = v_product.id;

    FOR v_variant_id IN SELECT jsonb_array_elements_text(COALESCE(v_item->'variant_ids', '[]'::jsonb)) LOOP
      SELECT * INTO v_var FROM product_variants
      WHERE id = v_variant_id::uuid AND product_id = v_product.id
      FOR UPDATE;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'La opción elegida de "%" ya no existe', v_product.name;
      END IF;

      IF v_var.stock < v_qty THEN
        RAISE EXCEPTION 'Stock insuficiente para "%" (%): quedan % unidades', v_product.name, v_var.label, v_var.stock;
      END IF;

      UPDATE product_variants SET stock = stock - v_qty WHERE id = v_var.id;
    END LOOP;

    v_subtotal := v_subtotal + (v_product.price * v_qty);
    v_final_items := v_final_items || jsonb_strip_nulls(jsonb_build_object(
      'product_id', v_product.id,
      'name', v_product.name,
      'price', v_product.price,
      'quantity', v_qty,
      'image', COALESCE(v_product.images[1], ''),
      'variant', v_variant
    ));
  END LOOP;

  IF NOT is_admin() THEN
    v_max_discount := round(v_subtotal * 0.15, 2);
    IF v_discount > v_max_discount THEN
      RAISE EXCEPTION 'Los empleados pueden descontar como máximo 15%% del total ($%). Para un descuento mayor pedile al dueño que lo cargue.', v_max_discount;
    END IF;
  END IF;

  v_surcharge_percent := get_surcharge_percent('mostrador_' || v_method);
  v_surcharge := round(GREATEST(v_subtotal - v_discount, 0) * (COALESCE(v_surcharge_percent, 0) / 100), 2);

  v_total := GREATEST(v_subtotal - v_discount, 0) + v_surcharge;

  INSERT INTO orders (
    customer_name, status, shipping_method, channel, payment_method, notes, total, surcharge_amount, items, created_by
  ) VALUES (
    COALESCE(NULLIF(TRIM(p_customer_name), ''), 'Cliente de mostrador'),
    'entregado',
    'retiro',
    'mostrador',
    v_method,
    p_notes,
    v_total,
    v_surcharge,
    v_final_items,
    auth.uid()
  )
  RETURNING * INTO v_order;

  RETURN v_order;
END;
$$;

REVOKE ALL ON FUNCTION register_counter_sale(jsonb, text, text, text, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION register_counter_sale(jsonb, text, text, text, numeric) TO authenticated;
