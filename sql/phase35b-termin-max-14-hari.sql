-- ═══════════════════════════════════════════════════════════════
-- Phase 35b — Termin pembayaran maksimal 14 hari (aturan owner, 6 Des 2026)
--
-- Sebelumnya:
--   • orders.pembayaran default 'Kredit 30 Hari'
--   • orders_auto_invoice cuma kenal 'Termin 30 Hari' (pakai due_date apa adanya);
--     'Kredit 30 Hari' malah dapet JT = hari ini.
--   • notify_new_order_wa cuma nampilin JT buat 'Termin 30 Hari' + link ke
--     admin-orders.html (udah dipensiunkan).
--   • konsi_rekap_after_insert bikin faktur rekap konsi JT +30 hari.
--
-- Sesudah ini:
--   • default pembayaran = 'Tunai'.
--   • faktur otomatis: kalau pembayaran Termin/Kredit → JT = due_date, tapi
--     paling lambat tgl faktur + 14 hari. Selain itu JT = hari ini (sama kayak dulu).
--   • notif WA admin: JT tampil buat semua 'Termin …', link ke CRM.
--   • faktur rekap konsi: JT +14 hari.
--
-- Cuma kena order/rekap BARU (trigger jalan pas order jadi 'Selesai' dan belum
-- punya faktur). Data simulasi Nov 2026 gak disentuh.
-- notify_customer_new_invoice SENGAJA gak diubah (masih cek 'Termin 30 Hari',
-- jadi gak ngirim WA ke customer) sampai data WA PIC customer siap.
-- ═══════════════════════════════════════════════════════════════

ALTER TABLE public.orders ALTER COLUMN pembayaran SET DEFAULT 'Tunai';

CREATE OR REPLACE FUNCTION public.orders_auto_invoice()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE
  existing_inv_id BIGINT;
  new_no_invoice TEXT;
  invoice_due DATE;
  today DATE := CURRENT_DATE;
  termin_max CONSTANT INT := 14;
BEGIN
  IF NEW.status <> 'Selesai' THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND OLD.status = 'Selesai' THEN RETURN NEW; END IF;
  IF COALESCE(NEW.total_nilai, 0) <= 0 THEN RETURN NEW; END IF;

  -- Skip Konsi titipan (bukan omzet, cuma inventory move)
  IF COALESCE(NEW.channel_sistem,'') ILIKE '%konsinyasi%' THEN RETURN NEW; END IF;

  SELECT id INTO existing_inv_id FROM public.invoices WHERE order_id = NEW.id LIMIT 1;
  IF existing_inv_id IS NOT NULL THEN
    UPDATE public.invoices SET status = 'Pending'
      WHERE id = existing_inv_id AND status IN ('Batal','Dibatalkan');
    RETURN NEW;
  END IF;

  -- Termin max 14 hari dari tgl faktur
  IF COALESCE(NEW.pembayaran,'') ~* '^(termin|kredit)' THEN
    invoice_due := LEAST(COALESCE(NEW.due_date, today + termin_max), today + termin_max);
  ELSE
    invoice_due := today;
  END IF;

  new_no_invoice := 'INV-' || to_char(today, 'YYMM') || '-' || NEW.id::text;

  INSERT INTO public.invoices(
    no_invoice, customer_nama, customer_tipe, customer_sistem,
    tgl_invoice, jatuh_tempo, total, status, order_id
  ) VALUES (
    new_no_invoice, COALESCE(NEW.customer_nama, 'Guest'),
    NEW.channel_tipe, NEW.channel_sistem, today, invoice_due, NEW.total_nilai,
    CASE WHEN NEW.pembayaran IN ('QRIS','Transfer Bank') THEN 'Lunas' ELSE 'Pending' END,
    NEW.id
  );
  RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION public.notify_new_order_wa()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions'
AS $function$
DECLARE
  fonnte_token TEXT; admin_wa TEXT; fonnte_enabled TEXT;
  msg TEXT; order_time TEXT; produk_detail TEXT; termin_info TEXT;
BEGIN
  IF NEW.status <> 'Pending' AND NEW.status <> 'Baru' THEN RETURN NEW; END IF;
  BEGIN
    SELECT value INTO fonnte_token FROM public.config WHERE key='fonnte_token';
    SELECT value INTO admin_wa FROM public.config WHERE key='fonnte_admin_wa';
    SELECT value INTO fonnte_enabled FROM public.config WHERE key='fonnte_enabled';
    IF fonnte_enabled IS NULL OR fonnte_enabled <> 'true'
       OR fonnte_token IS NULL OR fonnte_token='YOUR_FONNTE_TOKEN_HERE' OR fonnte_token=''
       OR admin_wa IS NULL OR admin_wa='' THEN RETURN NEW; END IF;
    order_time := to_char(NOW() AT TIME ZONE 'Asia/Makassar', 'DD Mon YYYY HH24:MI');
    produk_detail := COALESCE(NEW.produk, '(detail via CRM)');
    IF COALESCE(NEW.pembayaran,'') ILIKE 'Termin%' AND NEW.due_date IS NOT NULL THEN
      termin_info := E'\n📆 Jatuh Tempo: ' || to_char(NEW.due_date, 'DD Mon YYYY');
    ELSE termin_info := ''; END IF;
    msg := E'🆕 *ORDER BARU — FINDEST SPORT*\n\n' ||
      E'📋 *' || COALESCE(NEW.no_order, 'ORDER #' || NEW.id::text) || E'*\n' ||
      E'👤 ' || COALESCE(NEW.customer_nama, '—') || E'\n' ||
      E'🏷 ' || COALESCE(NEW.channel_tipe, 'Public') || E'\n\n' ||
      E'📦 *Produk:*\n' || produk_detail || E'\n\n' ||
      E'💰 *Total:* Rp ' || to_char(NEW.total_nilai, 'FM999,999,999') || E'\n' ||
      E'💳 *Bayar:* ' || COALESCE(NEW.pembayaran, '—') || termin_info || E'\n\n' ||
      E'🕒 ' || order_time || E'\n\n' ||
      E'👉 Cek di CRM (Sales → Orders):\nhttps://findestsport.github.io/Findest-crm/';
    PERFORM net.http_post(
      url := 'https://api.fonnte.com/send',
      headers := jsonb_build_object('Authorization', fonnte_token, 'Content-Type', 'application/json'),
      body := jsonb_build_object('target', admin_wa, 'message', msg, 'countryCode', '62')
    );
  EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'Fonnte notify failed: %', SQLERRM; END;
  RETURN NEW;
END $function$;

CREATE OR REPLACE FUNCTION public.konsi_rekap_after_insert()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $function$
DECLARE new_no_invoice TEXT; new_inv_id BIGINT; today DATE := CURRENT_DATE;
BEGIN
  IF NEW.konsi_id IS NOT NULL THEN
    UPDATE public.konsinyasi
    SET qty_terjual = COALESCE(qty_terjual,0) + COALESCE(NEW.qty_terjual_bulan,0),
        qty_retur   = COALESCE(qty_retur,0)   + COALESCE(NEW.qty_retur_bulan,0),
        tgl_rekon   = NEW.tgl_rekon
    WHERE id = NEW.konsi_id;
  END IF;
  IF COALESCE(NEW.nilai_terjual,0) > 0 AND NEW.invoice_id IS NULL THEN
    new_no_invoice := 'INV-KONSI-' || to_char(NEW.bulan,'YYMM') || '-' || NEW.id::text;
    INSERT INTO public.invoices(no_invoice, customer_nama, customer_tipe, customer_sistem, tgl_invoice, jatuh_tempo, total, status)
    VALUES (new_no_invoice, NEW.outlet, 'Konsinyasi Rekap', 'Konsinyasi Rekap Bulanan', today, today + INTERVAL '14 days', NEW.nilai_terjual, 'Pending')
    RETURNING id INTO new_inv_id;
    UPDATE public.konsi_rekap_bulanan SET invoice_id = new_inv_id WHERE id = NEW.id;
  END IF;
  RETURN NEW;
END $function$;

