-- Phase 19g — Reminder WA: status terkirim JUJUR (2 fase)
-- ─────────────────────────────────────────────────────────────
-- MASALAH:
--   Badge "🔔T1" / toast "terkirim" nongol walau WA GAGAL kekirim
--   (contoh: device Fonnte disconnect). Sebabnya send_reminder_for_invoice
--   nandai "terkirim" begitu request MASUK ANTRIAN pg_net, bukan setelah
--   Fonnte beneran nerima.
--
-- KENAPA GAK BISA 1 FUNGSI:
--   pg_net (net.http_post) baru beneran ngirim request SETELAH transaksi
--   pemanggil COMMIT. Jadi kalau kita nungguin respons di DALAM fungsi yg
--   sama, respons gak akan pernah kebaca (request-nya belum ke-dispatch).
--   (Udah dites: poll di fungsi yg sama -> got_response=false selalu.)
--
-- SOLUSI (2 fase, dipanggil berurutan oleh frontend sendManualReminder):
--   Fase 1  send_reminder_for_invoice(invoice_id)
--             -> kirim ke Fonnte, balikin req_id. BELUM nandai terkirim.
--   Fase 2  check_reminder_result(invoice_id, req_id)  [transaksi terpisah]
--             -> baca net._http_response buat req_id itu (sekarang kebaca
--                karena fase 1 udah commit & pg_net udah dispatch),
--                parse {"status":true/false}, tandai terkirim HANYA kalau
--                status=true. Kalau gagal balikin reason yg udah diterjemahin.
--
-- Masih termasuk dari 19e: fallback nomor by-nama + normalisasi nomor.
-- Catatan: send_overdue_reminders (auto harian) belum dua-fase — follow-up terpisah.

-- ===== FASE 1 =====
CREATE OR REPLACE FUNCTION public.send_reminder_for_invoice(p_invoice_id BIGINT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  inv RECORD; fonnte_token TEXT; fonnte_enabled TEXT;
  msg TEXT; produk_section TEXT;
  days_overdue INT; target_tier INT;
  nl TEXT := chr(10);
  wa_target TEXT; send_req_id BIGINT;
BEGIN
  SELECT i.id, i.no_invoice, i.customer_nama, i.total, i.jatuh_tempo, i.status,
         o.customer_id, o.produk AS order_produk,
         COALESCE(NULLIF(c.wa,''), cbyname.wa) AS cust_wa
  INTO inv
  FROM public.invoices i
  LEFT JOIN public.orders o ON o.id = i.order_id
  LEFT JOIN public.customers c ON c.id = o.customer_id
  LEFT JOIN LATERAL (
    SELECT c2.wa FROM public.customers c2
    WHERE lower(trim(c2.nama)) = lower(trim(i.customer_nama)) AND COALESCE(c2.wa,'') <> ''
    ORDER BY c2.id LIMIT 1
  ) cbyname ON TRUE
  WHERE i.id = p_invoice_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Invoice tidak ditemukan'); END IF;
  IF inv.status = 'Lunas' THEN RETURN jsonb_build_object('ok', false, 'error', 'Invoice sudah Lunas'); END IF;

  SELECT value INTO fonnte_enabled FROM public.config WHERE key='fonnte_enabled';
  IF fonnte_enabled IS NULL OR fonnte_enabled <> 'true' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Fonnte belum di-enable'); END IF;
  SELECT value INTO fonnte_token FROM public.config WHERE key='fonnte_token';
  IF fonnte_token IS NULL OR fonnte_token = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Fonnte token belum di-set'); END IF;

  wa_target := regexp_replace(COALESCE(inv.cust_wa,''), '[^0-9]', '', 'g');
  IF wa_target = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Customer "' || inv.customer_nama || '" belum punya nomor WA'); END IF;

  days_overdue := GREATEST((CURRENT_DATE - inv.jatuh_tempo)::INT, 1);
  IF days_overdue >= 14 THEN target_tier := 3;
  ELSIF days_overdue >= 7 THEN target_tier := 2;
  ELSE target_tier := 1; END IF;

  IF inv.order_produk IS NOT NULL AND inv.order_produk <> '' THEN
    produk_section := nl || '*Detail Order:*' || nl || inv.order_produk || nl;
  ELSE produk_section := ''; END IF;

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

  SELECT net.http_post(
    url := 'https://api.fonnte.com/send',
    headers := jsonb_build_object('Authorization', fonnte_token, 'Content-Type', 'application/json'),
    body := jsonb_build_object('target', wa_target, 'message', msg, 'countryCode', '62')
  ) INTO send_req_id;

  RETURN jsonb_build_object('ok', true, 'phase', 'queued', 'req_id', send_req_id,
    'invoice_id', inv.id, 'no_invoice', inv.no_invoice, 'customer', inv.customer_nama,
    'wa_target', wa_target, 'tier', target_tier, 'days_overdue', days_overdue);
END $$;

-- ===== FASE 2 =====
CREATE OR REPLACE FUNCTION public.check_reminder_result(p_invoice_id BIGINT, p_req_id BIGINT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, extensions AS $$
DECLARE
  inv RECORD; fonnte_token TEXT; admin_wa TEXT; admin_msg TEXT;
  resp_content TEXT; resp_err TEXT; got_resp BOOLEAN := false;
  days_overdue INT; target_tier INT; err_text TEXT := NULL; nl TEXT := chr(10);
BEGIN
  SELECT id, no_invoice, customer_nama, total, jatuh_tempo
  INTO inv FROM public.invoices WHERE id = p_invoice_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'error', 'Invoice tidak ditemukan'); END IF;

  days_overdue := GREATEST((CURRENT_DATE - inv.jatuh_tempo)::INT, 1);
  IF days_overdue >= 14 THEN target_tier := 3;
  ELSIF days_overdue >= 7 THEN target_tier := 2;
  ELSE target_tier := 1; END IF;

  FOR i IN 1..25 LOOP
    SELECT content, error_msg INTO resp_content, resp_err
    FROM net._http_response WHERE id = p_req_id;
    IF FOUND THEN got_resp := true; EXIT; END IF;
    PERFORM pg_sleep(0.2);
  END LOOP;

  IF NOT got_resp THEN
    RETURN jsonb_build_object('ok', false, 'pending', true,
      'error', 'Belum ada konfirmasi dari Fonnte. Tunggu sebentar lalu cek status invoice.');
  END IF;
  IF resp_err IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Koneksi ke Fonnte gagal: ' || resp_err); END IF;

  IF resp_content IS NOT NULL AND left(btrim(resp_content),1) = '{'
     AND (resp_content::jsonb ->> 'status') = 'true' THEN
    UPDATE public.invoices
    SET last_reminder_sent = CURRENT_DATE,
        last_reminder_tier = GREATEST(COALESCE(last_reminder_tier,0), target_tier)
    WHERE id = inv.id;

    IF target_tier >= 2 THEN
      SELECT value INTO fonnte_token FROM public.config WHERE key='fonnte_token';
      SELECT value INTO admin_wa FROM public.config WHERE key='fonnte_admin_wa';
      IF admin_wa IS NOT NULL AND admin_wa <> '' AND fonnte_token IS NOT NULL THEN
        admin_msg := '[Manual Reminder T' || target_tier || '] ' || inv.no_invoice || nl ||
                     'Customer: ' || COALESCE(inv.customer_nama,'-') || nl ||
                     'Total: Rp ' || to_char(inv.total,'FM999G999G999G990') || nl ||
                     'Overdue: ' || days_overdue || ' hari (manual)';
        BEGIN
          PERFORM net.http_post(url := 'https://api.fonnte.com/send',
            headers := jsonb_build_object('Authorization', fonnte_token, 'Content-Type', 'application/json'),
            body := jsonb_build_object('target', admin_wa, 'message', admin_msg, 'countryCode', '62'));
        EXCEPTION WHEN OTHERS THEN NULL; END;
      END IF;
    END IF;

    RETURN jsonb_build_object('ok', true, 'tier', target_tier, 'customer', inv.customer_nama,
      'no_invoice', inv.no_invoice, 'days_overdue', days_overdue);
  END IF;

  err_text := CASE WHEN resp_content IS NOT NULL AND left(btrim(resp_content),1) = '{'
                   THEN resp_content::jsonb ->> 'reason' ELSE NULL END;
  IF err_text ILIKE '%disconnect%' THEN
    err_text := 'Device WhatsApp Fonnte lagi DISCONNECT. Reconnect dulu di dashboard Fonnte (Device -> Connect).';
  ELSIF err_text ILIKE '%token%' THEN
    err_text := 'Token Fonnte tidak valid / berubah. Perlu update token.';
  ELSIF err_text IS NULL OR err_text = '' THEN
    err_text := 'Gagal kirim WA (respons Fonnte: ' || left(COALESCE(resp_content,'-'),140) || ')';
  END IF;
  RETURN jsonb_build_object('ok', false, 'error', err_text);
END $$;

GRANT EXECUTE ON FUNCTION public.check_reminder_result(BIGINT, BIGINT) TO authenticated, anon;
