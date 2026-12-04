-- ═══════════════════════════════════════════════════════════════
-- Phase 25 — Security: tutup akses anon (kunci publik) yang kebuka
--
-- Kunci anon ada di halaman publik (catalog/pricelist/promo/investor),
-- jadi siapa pun bisa pakai. Sebelum fase ini anon bisa:
--   • baca SEMUA config (token Fonnte, PIN admin/investor, saldo kas, modal)
--   • UPDATE products (harga, hpp, stok)
--   • baca products.hpp / mk_konsi / mk_bp (modal & margin)
--   • tulis/hapus konsi_returns, baca semua *_archive
--
-- Diterapkan lewat Supabase MCP dalam 3 langkah (urutan penting biar
-- halaman publik gak rusak):
--   25a  DB-only, aman langsung
--   25b  RPC verify_pin (aditif)
--   25c  SETELAH halaman baru live: cabut kolom modal & PIN dari anon
--
-- WAJIB setelah ini: ganti (rotate) token Fonnte di dashboard Fonnte —
-- token lama sempat kebaca publik. Masukin token baru lewat CRM Settings.
-- ═══════════════════════════════════════════════════════════════

-- ─── 25a ─────────────────────────────────────────────────────
DROP POLICY IF EXISTS "anon update" ON public.products;

DROP POLICY IF EXISTS "anon read" ON public.config;
CREATE POLICY "anon read public keys" ON public.config
  FOR SELECT TO anon
  USING (key = ANY (ARRAY[
    'catalog_wa','catalog_wa_name','catalog_bank_nama','catalog_bank_rekening',
    'catalog_bank_atas_nama','catalog_qris_url','catalog_default_markup',
    'target_bulan','target_mix_fnb','target_mix_konsi','target_mix_public',
    'company_name','company_alamat','company_telp','bank_nama','bank_rekening',
    'bank_atas_nama','faktur_ppn','faktur_diskon_per_item',
    'admin_pin','investor_pin'   -- sementara, dicabut di 25c
  ]));

DROP POLICY IF EXISTS anon_all_kr ON public.konsi_returns;
CREATE POLICY kr_auth_all ON public.konsi_returns FOR ALL TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY kr_anon_read ON public.konsi_returns FOR SELECT TO anon USING (true);

DROP POLICY IF EXISTS anon_read_orders_arch ON public.orders_archive;
DROP POLICY IF EXISTS anon_read_inv_arch ON public.invoices_archive;
DROP POLICY IF EXISTS anon_read_pay_arch ON public.payments_archive;
DROP POLICY IF EXISTS anon_read_del_arch ON public.deliveries_archive;
DROP POLICY IF EXISTS anon_read_exp_arch ON public.expenses_archive;
CREATE POLICY auth_read_orders_arch ON public.orders_archive FOR SELECT TO authenticated USING (true);
CREATE POLICY auth_read_inv_arch ON public.invoices_archive FOR SELECT TO authenticated USING (true);
CREATE POLICY auth_read_pay_arch ON public.payments_archive FOR SELECT TO authenticated USING (true);
CREATE POLICY auth_read_del_arch ON public.deliveries_archive FOR SELECT TO authenticated USING (true);
CREATE POLICY auth_read_exp_arch ON public.expenses_archive FOR SELECT TO authenticated USING (true);

-- ─── 25b: cek PIN di server ─────────────────────────────────
CREATE TABLE IF NOT EXISTS public.pin_attempts (
  id bigserial PRIMARY KEY,
  which text NOT NULL,
  ok boolean NOT NULL,
  at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.pin_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pin_attempts FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.verify_pin(p_which text, p_pin text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_real text; v_fails int; v_ok boolean;
BEGIN
  IF p_which NOT IN ('admin_pin','investor_pin') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'invalid');
  END IF;
  DELETE FROM public.pin_attempts WHERE at < now() - interval '1 day';
  SELECT count(*) INTO v_fails FROM public.pin_attempts
   WHERE which = p_which AND NOT ok AND at > now() - interval '15 minutes';
  IF v_fails >= 20 THEN RETURN jsonb_build_object('ok', false, 'error', 'locked'); END IF;
  SELECT trim(value) INTO v_real FROM public.config WHERE key = p_which;
  v_ok := coalesce(v_real, '') <> '' AND trim(coalesce(p_pin, '')) = v_real;
  INSERT INTO public.pin_attempts(which, ok) VALUES (p_which, v_ok);
  RETURN jsonb_build_object('ok', v_ok);
END $$;
REVOKE ALL ON FUNCTION public.verify_pin(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.verify_pin(text, text) TO anon, authenticated;

-- ─── 25c: SETELAH catalog/order/investor/admin-orders versi baru live ─
-- Modal & margin per produk gak bisa dibaca anon lagi
REVOKE SELECT ON public.products FROM anon;
GRANT SELECT (id, nama, brand, kategori, harga, satuan, status, created_at, foto_url,
              deskripsi, video_url, stok, minimum_stok, sort_order, promo_konsi, promo_bp)
  ON public.products TO anon;

-- PIN gak bisa dibaca anon lagi (udah dicek via verify_pin)
DROP POLICY IF EXISTS "anon read public keys" ON public.config;
CREATE POLICY "anon read public keys" ON public.config
  FOR SELECT TO anon
  USING (key = ANY (ARRAY[
    'catalog_wa','catalog_wa_name','catalog_bank_nama','catalog_bank_rekening',
    'catalog_bank_atas_nama','catalog_qris_url','catalog_default_markup',
    'target_bulan','target_mix_fnb','target_mix_konsi','target_mix_public',
    'company_name','company_alamat','company_telp','bank_nama','bank_rekening',
    'bank_atas_nama','faktur_ppn','faktur_diskon_per_item'
  ]));
