-- phase25 — Kunci RPC admin dari anon (SECURITY FIX)
-- Applied via Supabase migration: lock_admin_rpcs_from_anon
--
-- Masalah: Supabase otomatis kasih EXECUTE ke anon untuk fungsi baru di schema public.
-- Anon key itu ditanam di halaman publik (promo/pricelist/catalog), jadi SIAPA AJA bisa
-- manggil RPC admin: blast WA ke semua customer (makan kuota Fonnte), ubah HPP/margin/
-- lantai untung/harga promo, dan baca modal (get_bundles_admin / get_brand_margins).
-- Fungsinya SECURITY DEFINER dan gak ngecek auth sama sekali.
--
-- Fix: cabut EXECUTE dari PUBLIC + anon, kasih ke authenticated (login CRM) + service_role.
-- Yang TETAP publik (dipakai halaman publik): get_pricelist, get_pricelist_meta, get_promo,
-- get_promo_bundles, get_promo_meta, get_promo_hook, get_konsi_turnover_historical,
-- _rp, _tgl_id, is_gm, get_user_role.
--
-- ATURAN KE DEPAN: tiap bikin RPC admin baru, WAJIB tambahin
--   REVOKE EXECUTE ON FUNCTION public.<fn>(<args>) FROM PUBLIC, anon;
--   GRANT  EXECUTE ON FUNCTION public.<fn>(<args>) TO authenticated, service_role;
-- Rollback (kalau perlu): GRANT EXECUTE ... TO anon;

DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname IN (
      'broadcast_pricelist','broadcast_promo','test_broadcast_pricelist','test_broadcast_promo',
      'check_reminder_result','delete_bundle','reset_promo','save_bundle','save_product_hpp',
      'set_brand_margin','set_pl_effective','set_pl_round','set_pl_settings','set_product_margin',
      'set_product_promo','set_promo_meta','toggle_bundle',
      'get_bundles_admin','get_brand_margins','get_pl_settings','check_broadcast_result',
      '_norm_price','_promo_bundles_text')
  LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', r.sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', r.sig);
  END LOOP;
END $$;
