-- phase22 — Margin per PRODUK (ganti margin per brand)
-- Alasan: markup % seragam bikin barang mahal keliatan makin mahal.
-- Sekarang tiap produk punya margin % sendiri (Konsi & Beli Putus),
-- di-seed dari margin efektif lama supaya harga TIDAK berubah saat cutover.
-- Applied via Supabase migration: pricelist_per_product_margin

-- 1) Kolom margin per produk (persen, boleh NULL -> fallback brand/global)
ALTER TABLE public.products ADD COLUMN IF NOT EXISTS mk_konsi numeric;
ALTER TABLE public.products ADD COLUMN IF NOT EXISTS mk_bp numeric;

-- 2) Seed dari margin efektif sekarang (brand override -> kalau tidak ada, default global)
UPDATE public.products p SET
  mk_konsi = bm.markup_konsi,
  mk_bp    = bm.markup_bp
FROM public.pricelist_brand_margin bm
WHERE bm.brand = p.brand;

UPDATE public.products p SET
  mk_konsi = COALESCE((SELECT NULLIF(value,'')::numeric FROM public.config WHERE key='pl_markup_konsi'),50)
WHERE p.mk_konsi IS NULL;
UPDATE public.products p SET
  mk_bp = COALESCE((SELECT NULLIF(value,'')::numeric FROM public.config WHERE key='pl_markup_bp'),13)
WHERE p.mk_bp IS NULL;

-- 3) Simpan margin per produk (NULL = pakai default)
CREATE OR REPLACE FUNCTION public.set_product_margin(p_id bigint, p_konsi numeric, p_bp numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
BEGIN
  IF p_konsi IS NOT NULL AND (p_konsi < 0 OR p_konsi > 500) THEN
    RETURN jsonb_build_object('ok',false,'error','Margin Konsi tidak valid (0-500)'); END IF;
  IF p_bp IS NOT NULL AND (p_bp < 0 OR p_bp > 500) THEN
    RETURN jsonb_build_object('ok',false,'error','Margin Beli Putus tidak valid (0-500)'); END IF;
  UPDATE public.products SET mk_konsi = p_konsi, mk_bp = p_bp WHERE id = p_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'error','Produk tidak ditemukan'); END IF;
  INSERT INTO public.config(key,value) VALUES('pl_updated',to_char(CURRENT_DATE,'YYYY-MM-DD'))
    ON CONFLICT(key) DO UPDATE SET value=EXCLUDED.value;
  RETURN jsonb_build_object('ok',true);
END $function$;

-- 4) Harga pakai margin PER PRODUK dulu, lalu brand, lalu default global
CREATE OR REPLACE FUNCTION public.get_pricelist(p_channel text)
RETURNS TABLE(id bigint, brand text, kategori text, nama text, satuan text, foto_url text, harga_jual bigint)
LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS $function$
  WITH cfg AS (
    SELECT COALESCE((SELECT NULLIF(value,'')::numeric FROM config WHERE key='pl_round'),500) AS rnd,
           (SELECT NULLIF(value,'')::numeric FROM config WHERE key='pl_markup_konsi') AS gk,
           (SELECT NULLIF(value,'')::numeric FROM config WHERE key='pl_markup_bp') AS gb
  )
  SELECT p.id, p.brand, p.kategori, p.nama, p.satuan, p.foto_url,
    (round(
       p.hpp * (1 + COALESCE(
         CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN p.mk_konsi ELSE p.mk_bp END,
         CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN bm.markup_konsi ELSE bm.markup_bp END,
         CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN (SELECT gk FROM cfg) ELSE (SELECT gb FROM cfg) END,
         0)/100.0)
       / (SELECT rnd FROM cfg)
     ) * (SELECT rnd FROM cfg))::BIGINT AS harga_jual
  FROM public.products p
  LEFT JOIN public.pricelist_brand_margin bm ON bm.brand = p.brand
  WHERE p.status='Aktif' AND COALESCE(p.hpp,0) > 0
  ORDER BY p.kategori NULLS LAST, p.brand NULLS LAST, p.nama;
$function$;
