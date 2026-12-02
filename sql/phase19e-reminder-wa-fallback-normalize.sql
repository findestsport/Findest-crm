-- Phase 19e — Reminder WA: fallback by-nama + normalisasi nomor
-- ─────────────────────────────────────────────────────────────
-- MASALAH yang difix:
--   Customer "MODE CEMAGI" (dan belasan lainnya) punya nomor WA di tabel
--   customers, TAPI tombol kirim reminder bilang "belum punya nomor WA".
--   Sebabnya: send_reminder_for_invoice baca nomor lewat rantai
--     invoices.order_id -> orders.customer_id -> customers.wa
--   dan banyak order lama punya customer_id = NULL (form order dulu cuma
--   simpan customer_nama, bukan customer_id), jadi join-nya putus -> wa NULL.
--
-- FIX DB (file ini):
--   1. Fallback: kalau join via customer_id gak dapet nomor, cari customer
--      yang namanya sama (customers.nama = invoices.customer_nama) yang punya wa.
--   2. Normalisasi nomor sebelum kirim ke Fonnte: buang spasi, strip, "+",
--      dan karakter unicode tak-kelihatan (nomor yg di-copy dari kontak iPhone
--      sering bawa LTR/POP mark + non-breaking hyphen -> bikin gagal kirim).
--
-- FIX LAIN (di luar file ini, sudah dijalankan):
--   - Backfill: UPDATE orders.customer_id by nama buat 16 order lama.
--   - Code: addOrd() di index.html sekarang simpan customer_id saat buat order.

CREATE OR REPLACE FUNCTION public.send_reminder_for_invoice(p_invoice_id BIGINT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  inv RECORD; fonnte_token TEXT; fonnte_enabled TEXT; admin_wa TEXT;
  msg TEXT; admin_msg TEXT; produk_section TEXT;
  days_overdue INT; target_tier INT;
  sent_cust BOOLEAN := false; sent_adm BOOLEAN := false; err_text TEXT := NULL;
  nl TEXT := chr(10);
  wa_target TEXT;
BEGIN
  -- cust_wa: utamakan customer yg ke-link via order; kalau kosong, fallback match by nama
  SELECT i.id, i.no_invoice, i.customer_nama, i.total, i.jatuh_tempo, i.status,
         o.customer_id, o.produk AS order_produk,
         COALESCE(NULLIF(c.wa,''), cbyname.wa) AS cust_wa
  INTO inv
  FROM public.invoices i
  LEFT JOIN public.orders o ON o.id = i.order_id
  LEFT JOIN public.customers c ON c.id = o.customer_id
  LEFT JOIN LATERAL (
    SELECT c2.wa FROM public.customers c2
    WHERE lower(trim(c2.nama)) = lower(trim(i.customer_nama))
      AND COALESCE(c2.wa,'') <> ''
    ORDER BY c2.id
    LIMIT 1
  ) cbyname ON TRUE
  WHERE i.id = p_invoice_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Invoice tidak ditemukan'); END IF;
  IF inv.status = 'Lunas' THEN RETURN jsonb_build_object('ok', false, 'error', 'Invoice sudah Lunas'); END IF;

  SELECT value INTO fonnte_enabled FROM public.config WHERE key='fonnte_enabled';
  IF fonnte_enabled IS NULL OR fonnte_enabled <> 'true' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Fonnte belum di-enable'); END IF;
  SELECT value INTO fonnte_token FROM public.config WHERE key='fonnte_token';
  SELECT value INTO admin_wa FROM public.config WHERE key='fonnte_admin_wa';
  IF fonnte_token IS NULL OR fonnte_token = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Fonnte token belum di-set'); END IF;

  -- Normalisasi nomor: buang spasi/strip/plus/karakter unicode (copy dari iPhone dsb)
  wa_target := regexp_replace(COALESCE(inv.cust_wa,''), '[^0-9]', '', 'g');
  IF wa_target = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer "' || inv.customer_nama || '" belum punya nomor WA'); END IF;

  days_overdue := GREATEST((CURRENT_DATE - inv.jatuh_tempo)::INT, 1);
  IF days_overdue >= 14 THEN target_tier := 3;
  ELSIF days_overdue >= 7 THEN target_tier := 2;
  ELSE target_tier := 1; END IF;

  -- Build produk section
  IF inv.order_produk IS NOT NULL AND inv.order_produk <> '' THEN
    produk_section := nl || '*Detail Order:*' || nl || inv.order_produk || nl;
  ELSE
    produk_section := '';
  END IF;

  IF target_tier = 1 THEN
    msg := '*Findest Sport - Reminder Pembayaran*' || nl || nl ||
           'Halo ' || COALESCE(inv.customer_nama,'Pelanggan') || ',' || nl || nl ||
           'Invoice berikut lewat jatuh tempo *' || days_overdue || ' hari*:' || nl ||
           '*No Faktur: ' || inv.no_invoice || '*' || nl ||
           'Total: Rp ' || to_char(inv.total,'FM999G999G999G990') || nl ||
           'Jatuh Tempo: ' || to_char(inv.jatuh_tempo,'DD Mon YYYY') || nl ||
           produk_section || nl ||
           'Mohon konfirmasi ya. *Cantumkan No Faktur ' || inv.no_invoice || '* saat kirim bukti transfer.';
  ELSIF target_tier = 2 THEN
    msg := '*Findest Sport - Follow Up Pembayaran*' || nl || nl ||
           'Halo ' || COALESCE(inv.customer_nama,'Pelanggan') || ',' || nl || nl ||
           'Invoice sudah lewat *' || days_overdue || ' hari*:' || nl ||
           '*No Faktur: ' || inv.no_invoice || '*' || nl ||
           'Total: Rp ' || to_char(inv.total,'FM999G999G999G990') || nl ||
           'Jatuh Tempo: ' || to_char(inv.jatuh_tempo,'DD Mon YYYY') || nl ||
           produk_section || nl ||
           'Mohon segera diselesaikan. *Cantumkan No Faktur ' || inv.no_invoice || '* saat kirim bukti transfer.';
  ELSE
    msg := '*Findest Sport - WARNING Pembayaran*' || nl || nl ||
           'Halo ' || COALESCE(inv.customer_nama,'Pelanggan') || ',' || nl || nl ||
           'Invoice sudah lewat *' || days_overdue || ' hari*:' || nl ||
           '*No Faktur: ' || inv.no_invoice || '*' || nl ||
           'Total: Rp ' || to_char(inv.total,'FM999G999G999G990') || nl ||
           'Jatuh Tempo: ' || to_char(inv.jatuh_tempo,'DD Mon YYYY') || nl ||
           produk_section || nl ||
           'Team kami akan follow-up langsung. *Cantumkan No Faktur ' || inv.no_invoice || '* saat kirim bukti transfer.';
  END IF;

  BEGIN
    PERFORM net.http_post(url := 'https://api.fonnte.com/send',
      headers := jsonb_build_object('Authorization', fonnte_token, 'Content-Type', 'application/json'),
      body := jsonb_build_object('target', wa_target, 'message', msg, 'countryCode', '62'));
    sent_cust := true;
  EXCEPTION WHEN OTHERS THEN err_text := SQLERRM; END;

  IF sent_cust AND target_tier >= 2 AND admin_wa IS NOT NULL AND admin_wa <> '' THEN
    admin_msg := '[Manual Reminder T' || target_tier || '] ' || inv.no_invoice || nl ||
                 'Customer: ' || COALESCE(inv.customer_nama,'-') || nl ||
                 'Total: Rp ' || to_char(inv.total,'FM999G999G999G990') || nl ||
                 'Overdue: ' || days_overdue || ' hari (manual)';
    BEGIN
      PERFORM net.http_post(url := 'https://api.fonnte.com/send',
        headers := jsonb_build_object('Authorization', fonnte_token, 'Content-Type', 'application/json'),
        body := jsonb_build_object('target', admin_wa, 'message', admin_msg, 'countryCode', '62'));
      sent_adm := true;
    EXCEPTION WHEN OTHERS THEN NULL; END;
  END IF;

  IF sent_cust THEN
    UPDATE public.invoices
    SET last_reminder_sent = CURRENT_DATE,
        last_reminder_tier = GREATEST(COALESCE(last_reminder_tier,0), target_tier)
    WHERE id = inv.id;
  END IF;

  RETURN jsonb_build_object(
    'ok', sent_cust, 'invoice_id', inv.id, 'no_invoice', inv.no_invoice,
    'customer', inv.customer_nama, 'wa_target', wa_target,
    'tier', target_tier, 'days_overdue', days_overdue,
    'sent_to_customer', sent_cust, 'sent_to_admin', sent_adm, 'error', err_text
  );
END $$;
