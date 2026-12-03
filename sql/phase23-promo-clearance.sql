-- phase23 — Promo / Clearance (anti-ED, tetep untung)
-- Applied via Supabase migration: promo_clearance_core
-- Harga promo per produk per channel, dijaga lantai untung (modal + floor%).
-- Broadcast WA ke BP + flyer print buat konsi (promo.html).

ALTER TABLE public.products ADD COLUMN IF NOT EXISTS promo_konsi numeric;
ALTER TABLE public.products ADD COLUMN IF NOT EXISTS promo_bp numeric;

INSERT INTO public.config(key,value) VALUES
 ('promo_floor_pct','5'),('promo_title','Promo Spesial'),('promo_until',''),('promo_note','')
ON CONFLICT(key) DO NOTHING;

-- Rupiah formatter (dot thousands)
CREATE OR REPLACE FUNCTION public._rp(n numeric)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT 'Rp ' || replace(to_char(round(COALESCE(n,0))::bigint,'FM999,999,999,999'),',','.');
$$;

-- set_product_promo(p_id,p_konsi,p_bp): simpan harga promo, dijaga lantai untung. NULL = clear.
-- get_promo(p_channel): item promo (harga_normal, harga_promo, hemat) buat page + broadcast.
-- get_promo_meta(): title, until, floor_pct, counts.
-- set_promo_meta / reset_promo.
-- broadcast_promo / test_broadcast_promo: kirim WA via Fonnte (mirror broadcast_pricelist).
-- (Definisi lengkap ada di Supabase; lihat migration promo_clearance_core.)

-- Safety net (DIBUAT, tapi trigger-nya di-DROP dulu karena user masih fase testing):
--   protect_hpp(): cegah HPP positif ketimpa 0/NULL gak sengaja.
--   Re-arm pas go-live:
--     CREATE TRIGGER trg_protect_hpp BEFORE UPDATE ON public.products
--       FOR EACH ROW EXECUTE FUNCTION public.protect_hpp();
CREATE OR REPLACE FUNCTION public.protect_hpp() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF COALESCE(NEW.hpp,0) = 0 AND COALESCE(OLD.hpp,0) > 0 THEN
    NEW.hpp := OLD.hpp;
  END IF;
  RETURN NEW;
END $$;
