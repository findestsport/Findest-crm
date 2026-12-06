-- phase36: Info kenaikan harga bulanan (dijadwalkan tgl 25, berlaku tgl 1)
-- Zar pilih produk + modal (HPP) baru + tanggal berlaku di CRM (Pricelist → 📈 Kenaikan Harga).
-- Halaman publik info-harga.html nampilin harga jual lama → baru per channel (tanpa HPP).
-- Pas tanggal berlaku, pg_cron nerapin HPP baru ke products (00:05 WITA). Bisa dibatalin sebelum itu.

CREATE TABLE IF NOT EXISTS public.price_changes (
  id          bigserial PRIMARY KEY,
  product_id  bigint NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  hpp_lama    bigint NOT NULL,
  hpp_baru    bigint NOT NULL CHECK (hpp_baru > 0),
  berlaku     date   NOT NULL,
  status      text   NOT NULL DEFAULT 'terjadwal' CHECK (status IN ('terjadwal','diterapkan','batal')),
  created_at  timestamptz NOT NULL DEFAULT now(),
  applied_at  timestamptz
);
CREATE UNIQUE INDEX IF NOT EXISTS price_changes_one_pending
  ON public.price_changes(product_id, berlaku) WHERE status='terjadwal';
ALTER TABLE public.price_changes ENABLE ROW LEVEL SECURITY;  -- akses cuma lewat RPC

-- Harga jual dari HPP, aturan margin sama persis dengan get_pricelist
CREATE OR REPLACE FUNCTION public._harga_jual(p_hpp numeric, p_product_id bigint, p_channel text)
RETURNS bigint LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  WITH cfg AS (
    SELECT COALESCE((SELECT NULLIF(value,'')::numeric FROM config WHERE key='pl_round'),500) AS rnd,
           (SELECT NULLIF(value,'')::numeric FROM config WHERE key='pl_markup_konsi') AS gk,
           (SELECT NULLIF(value,'')::numeric FROM config WHERE key='pl_markup_bp') AS gb
  )
  SELECT (round(p_hpp * (1 + COALESCE(
      CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN p.mk_konsi ELSE p.mk_bp END,
      CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN bm.markup_konsi ELSE bm.markup_bp END,
      CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN cfg.gk ELSE cfg.gb END, 0)/100.0) / cfg.rnd) * cfg.rnd)::bigint
  FROM products p CROSS JOIN cfg LEFT JOIN pricelist_brand_margin bm ON bm.brand = p.brand
  WHERE p.id = p_product_id;
$$;

CREATE OR REPLACE FUNCTION public.schedule_price_change(p_product_id bigint, p_hpp_baru bigint, p_berlaku text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_hpp bigint; v_date date; v_id bigint;
BEGIN
  BEGIN v_date := p_berlaku::date; EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok',false,'error','Tanggal berlaku gak valid'); END;
  IF v_date <= (now() AT TIME ZONE 'Asia/Makassar')::date THEN
    RETURN jsonb_build_object('ok',false,'error','Tanggal berlaku harus setelah hari ini'); END IF;
  IF COALESCE(p_hpp_baru,0) <= 0 THEN RETURN jsonb_build_object('ok',false,'error','Modal baru harus lebih dari 0'); END IF;
  SELECT hpp INTO v_hpp FROM products WHERE id = p_product_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Produk gak ketemu'); END IF;
  INSERT INTO price_changes(product_id, hpp_lama, hpp_baru, berlaku)
  VALUES (p_product_id, COALESCE(v_hpp,0), p_hpp_baru, v_date)
  ON CONFLICT (product_id, berlaku) WHERE status='terjadwal'
  DO UPDATE SET hpp_baru = EXCLUDED.hpp_baru, hpp_lama = EXCLUDED.hpp_lama, created_at = now()
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'id',v_id,
    'konsi_lama', _harga_jual(v_hpp, p_product_id,'konsi'), 'konsi_baru', _harga_jual(p_hpp_baru, p_product_id,'konsi'),
    'bp_lama', _harga_jual(v_hpp, p_product_id,'bp'), 'bp_baru', _harga_jual(p_hpp_baru, p_product_id,'bp'));
END $$;

CREATE OR REPLACE FUNCTION public.cancel_price_change(p_id bigint)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  UPDATE price_changes SET status='batal' WHERE id = p_id AND status='terjadwal';
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Jadwal gak ketemu / udah diterapkan'); END IF;
  RETURN jsonb_build_object('ok',true);
END $$;

CREATE OR REPLACE FUNCTION public.list_price_changes()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id',c.id,'product_id',c.product_id,'brand',p.brand,'nama',p.nama,'hpp_lama',c.hpp_lama,'hpp_baru',c.hpp_baru,
    'berlaku',c.berlaku,'status',c.status,
    'konsi_lama',_harga_jual(c.hpp_lama,c.product_id,'konsi'),'konsi_baru',_harga_jual(c.hpp_baru,c.product_id,'konsi'),
    'bp_lama',_harga_jual(c.hpp_lama,c.product_id,'bp'),'bp_baru',_harga_jual(c.hpp_baru,c.product_id,'bp'))
    ORDER BY c.berlaku DESC, p.brand, p.nama), '[]'::jsonb)
  FROM price_changes c JOIN products p ON p.id = c.product_id
  WHERE c.status='terjadwal' OR c.berlaku >= (now() AT TIME ZONE 'Asia/Makassar')::date - 45;
$$;

-- Dipanggil pg_cron tiap hari 00:05 WITA
CREATE OR REPLACE FUNCTION public.apply_due_price_changes()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE n int := 0; r record;
BEGIN
  FOR r IN SELECT * FROM price_changes
           WHERE status='terjadwal' AND berlaku <= (now() AT TIME ZONE 'Asia/Makassar')::date
           ORDER BY berlaku, id FOR UPDATE LOOP
    UPDATE products SET hpp = r.hpp_baru WHERE id = r.product_id;
    UPDATE price_changes SET status='diterapkan', applied_at = now() WHERE id = r.id;
    n := n + 1;
  END LOOP;
  IF n > 0 THEN
    INSERT INTO config(key,value) VALUES('pl_updated',to_char((now() AT TIME ZONE 'Asia/Makassar')::date,'YYYY-MM-DD'))
    ON CONFLICT(key) DO UPDATE SET value=EXCLUDED.value;
  END IF;
  RETURN jsonb_build_object('ok',true,'diterapkan',n);
END $$;

CREATE OR REPLACE FUNCTION public.set_info_harga_note(p_note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
BEGIN
  INSERT INTO config(key,value) VALUES('info_harga_note', left(COALESCE(p_note,''),220))
  ON CONFLICT(key) DO UPDATE SET value=EXCLUDED.value;
  RETURN jsonb_build_object('ok',true);
END $$;

-- PUBLIK (anon): cuma harga jual, gak ada HPP/margin
CREATE OR REPLACE FUNCTION public.get_info_harga(p_channel text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE v_today date := (now() AT TIME ZONE 'Asia/Makassar')::date; v_date date; v_items jsonb;
BEGIN
  SELECT min(berlaku) INTO v_date FROM price_changes WHERE status='terjadwal' AND berlaku >= v_today;
  IF v_date IS NULL THEN
    SELECT max(berlaku) INTO v_date FROM price_changes WHERE status='diterapkan' AND berlaku >= v_today - 10;
  END IF;
  IF v_date IS NULL THEN RETURN jsonb_build_object('ok',true,'items','[]'::jsonb); END IF;
  SELECT COALESCE(jsonb_agg(x ORDER BY x->>'kategori', x->>'brand', x->>'nama'),'[]'::jsonb) INTO v_items FROM (
    SELECT jsonb_build_object('brand',p.brand,'nama',p.nama,'kategori',p.kategori,'satuan',p.satuan,'foto_url',p.foto_url,
      'harga_lama',_harga_jual(c.hpp_lama,c.product_id,p_channel),'harga_baru',_harga_jual(c.hpp_baru,c.product_id,p_channel)) x
    FROM price_changes c JOIN products p ON p.id=c.product_id
    WHERE c.berlaku = v_date AND c.status IN ('terjadwal','diterapkan') AND p.status='Aktif'
  ) s WHERE (x->>'harga_lama')::bigint <> (x->>'harga_baru')::bigint;
  RETURN jsonb_build_object('ok',true,'berlaku',v_date,'berlaku_txt',_tgl_id(v_date),
    'sudah_berlaku', v_date <= v_today,
    'channel', CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN 'Konsinyasi' ELSE 'Beli Putus' END,
    'note',(SELECT NULLIF(value,'') FROM config WHERE key='info_harga_note'),
    'items',v_items);
END $$;

REVOKE EXECUTE ON FUNCTION public._harga_jual(numeric,bigint,text), public.schedule_price_change(bigint,bigint,text),
  public.cancel_price_change(bigint), public.list_price_changes(), public.apply_due_price_changes(),
  public.set_info_harga_note(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.schedule_price_change(bigint,bigint,text), public.cancel_price_change(bigint),
  public.list_price_changes(), public.set_info_harga_note(text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.apply_due_price_changes(), public._harga_jual(numeric,bigint,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_info_harga(text) TO anon, authenticated;

SELECT cron.schedule('terapkan-kenaikan-harga', '5 16 * * *', $$select public.apply_due_price_changes()$$);
