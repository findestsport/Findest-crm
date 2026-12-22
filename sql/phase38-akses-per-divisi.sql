-- ═══════════════════════════════════════════════════════════════
-- Phase 38 — Akses staf dibatasi per divisi, stok cuma bisa diubah GM
-- (permintaan owner 22 Des 2026: "hanya akses absen sama divisinya masing-masing,
--  ngeri ada edit-edit stok gudang")
--
-- SEBELUM: products, batches, konsinyasi, purchase_orders, payments, config, dll punya
--   policy "auth all" → SEMUA akun yang login bisa insert/update/delete, apa pun rolenya.
--   Akun Nonaktif juga masih bisa login penuh.
--
-- CARA KERJA: trigger penjaga per tabel (bukan ganti policy lama), jadi gampang dicabut.
--   Yang tetap jalan normal:
--     • GM
--     • server: bot WA konsi, cron, edge function, SQL Editor (auth.uid() kosong)
--     • efek otomatis dari tabel yang memang boleh diisi divisinya, mis. Sales nyelesaiin
--       order → trigger order motong stok (pg_trigger_depth() > 1)
--   Yang ditolak: tulis langsung ATAU lewat RPC (retur_from_konsi, save_product_hpp,
--   set_product_promo, wa_konsi_potong, ...) oleh akun selain divisinya.
--
-- Idempotent, aman di-run ulang. ROLLBACK ada di paling bawah.
-- ═══════════════════════════════════════════════════════════════
BEGIN;

-- ─── 1. Akun Nonaktif = gak punya akses ───
CREATE OR REPLACE FUNCTION public.get_user_role()
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp'
AS $$
DECLARE user_role TEXT;
BEGIN
  SELECT role INTO user_role FROM public.user_profiles
   WHERE id = auth.uid() AND COALESCE(status,'Aktif') = 'Aktif';
  RETURN COALESCE(user_role, 'staff');
END $$;

CREATE OR REPLACE FUNCTION public.akun_aktif()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public','pg_temp'
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_profiles
                  WHERE id = auth.uid() AND COALESCE(status,'Aktif') = 'Aktif');
$$;
REVOKE EXECUTE ON FUNCTION public.akun_aktif() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.akun_aktif() TO authenticated, service_role;

DO $$
DECLARE t record;
BEGIN
  FOR t IN SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = 'public' AND c.relkind = 'r' AND c.relrowsecurity
              AND c.relname <> 'user_profiles'      -- harus kebaca biar CRM bisa nampilin "akun nonaktif"
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS "akun aktif saja" ON public.%I', t.relname);
    EXECUTE format('CREATE POLICY "akun aktif saja" ON public.%I AS RESTRICTIVE FOR ALL TO authenticated
                    USING ((SELECT public.akun_aktif())) WITH CHECK ((SELECT public.akun_aktif()))', t.relname);
  END LOOP;
END $$;

-- ─── 2. Penjaga tulis per divisi ───
-- Argumen trigger = role selain GM yang boleh nulis tabel itu.
CREATE OR REPLACE FUNCTION public.jaga_akses_divisi()
RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public','pg_temp'
AS $$
DECLARE v_role text;
BEGIN
  IF auth.uid() IS NULL OR pg_trigger_depth() > 1 THEN RETURN NULL; END IF;
  v_role := public.get_user_role();
  IF v_role = 'gm' OR v_role = ANY (TG_ARGV) THEN RETURN NULL; END IF;
  RAISE EXCEPTION 'Akses ditolak: data % cuma bisa diubah GM%.', TG_TABLE_NAME,
    CASE WHEN TG_NARGS > 0 THEN ' / ' || array_to_string(TG_ARGV, ' / ') ELSE '' END
    USING ERRCODE = '42501';
END $$;

DO $$
DECLARE r record; v_args text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      -- stok & harga: GM saja (termasuk divisi Gudang: lihat boleh, ubah tidak)
      ('products','INSERT OR UPDATE OR DELETE',''),
      ('batches','INSERT OR UPDATE OR DELETE',''),
      ('konsinyasi','INSERT OR UPDATE OR DELETE',''),
      ('konsi_returns','INSERT OR UPDATE OR DELETE',''),
      ('konsi_rekap_bulanan','INSERT OR UPDATE OR DELETE',''),
      ('outlet_inventory','INSERT OR UPDATE OR DELETE',''),
      ('wa_konsi_transaksi','INSERT OR UPDATE OR DELETE',''),
      ('wa_group_outlet','INSERT OR UPDATE OR DELETE',''),
      ('price_changes','INSERT OR UPDATE OR DELETE',''),
      ('pricelist_brand_margin','INSERT OR UPDATE OR DELETE',''),
      ('promos','INSERT OR UPDATE OR DELETE',''),
      ('promo_bundles','INSERT OR UPDATE OR DELETE',''),
      ('promo_bundle_items','INSERT OR UPDATE OR DELETE',''),
      -- divisi masing-masing
      ('payments','INSERT OR UPDATE OR DELETE','finance'),
      ('purchase_orders','INSERT OR UPDATE OR DELETE','finance'),
      ('crm_contacts','INSERT OR UPDATE OR DELETE','sales'),
      ('crm_leads','INSERT OR UPDATE OR DELETE','sales'),
      ('visit_logs','INSERT OR UPDATE OR DELETE','sales'),
      ('kpi','INSERT OR UPDATE OR DELETE','hr'),
      ('notices','INSERT OR UPDATE OR DELETE','hr'),
      ('leaves','UPDATE OR DELETE','hr'),          -- ngajuin cuti tetap boleh semua
      ('absensi','DELETE','hr')                    -- absen masuk/pulang tetap boleh semua
    ) AS x(tabel, op, boleh)
  LOOP
    v_args := CASE WHEN r.boleh = '' THEN '' ELSE quote_literal(r.boleh) END;
    EXECUTE format('DROP TRIGGER IF EXISTS trg_jaga_akses ON public.%I', r.tabel);
    EXECUTE format('CREATE TRIGGER trg_jaga_akses BEFORE %s ON public.%I
                    FOR EACH STATEMENT EXECUTE FUNCTION public.jaga_akses_divisi(%s)', r.op, r.tabel, v_args);
  END LOOP;
END $$;

-- PO: Finance boleh nyatet & edit, tapi "Received" (= stok gudang nambah) cuma GM.
CREATE OR REPLACE FUNCTION public.jaga_po_received()
RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public','pg_temp'
AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_gm() AND (
       (TG_OP IN ('INSERT','UPDATE') AND NEW.status = 'Received')
    OR (TG_OP IN ('UPDATE','DELETE') AND OLD.status = 'Received')) THEN
    RAISE EXCEPTION 'Akses ditolak: PO Received (barang masuk gudang) cuma bisa diubah GM.' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_jaga_po_received ON public.purchase_orders;
CREATE TRIGGER trg_jaga_po_received BEFORE INSERT OR UPDATE OR DELETE ON public.purchase_orders
  FOR EACH ROW EXECUTE FUNCTION public.jaga_po_received();

-- config: GM saja, kecuali saldo kas buat Finance.
CREATE OR REPLACE FUNCTION public.jaga_config()
RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public','pg_temp'
AS $$
DECLARE v_role text; v_key text;
BEGIN
  IF TG_OP = 'DELETE' THEN v_key := OLD.key; ELSE v_key := NEW.key; END IF;
  IF auth.uid() IS NOT NULL AND pg_trigger_depth() = 1 THEN
    v_role := public.get_user_role();
    IF v_role <> 'gm' AND NOT (v_role = 'finance' AND TG_OP <> 'DELETE'
         AND v_key ~ '^(cash_start_|modal_kas_)'
         AND (TG_OP = 'INSERT' OR OLD.key = NEW.key)) THEN
      RAISE EXCEPTION 'Akses ditolak: pengaturan cuma bisa diubah GM.' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_jaga_config ON public.config;
CREATE TRIGGER trg_jaga_config BEFORE INSERT OR UPDATE OR DELETE ON public.config
  FOR EACH ROW EXECUTE FUNCTION public.jaga_config();

-- Token Fonnte, PIN, kunci webhook: cuma GM yang bisa baca.
DROP POLICY IF EXISTS "rahasia gm saja" ON public.config;
CREATE POLICY "rahasia gm saja" ON public.config AS RESTRICTIVE FOR SELECT TO authenticated
  USING (key !~ '(_token|_pin|webhook_key)$' OR (SELECT public.is_gm()));

-- ─── 3. Order Selesai oleh Sales tetap motong batch ───
-- products.stok dipotong trigger orders_stok_sync. Batch (FIFO) & item tanpa product_id
-- dulu dipotong browser; browser staf sekarang ditolak, jadi dipotong di sini.
-- Browser GM masih motong sendiri → trigger ini sengaja cuma buat non-GM biar gak dobel.
CREATE OR REPLACE FUNCTION public.orders_batch_fifo_staf()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public','pg_temp'
AS $$
DECLARE item jsonb; b record; v_nama text; v_sisa int; v_ambil int;
BEGIN
  IF auth.uid() IS NULL OR public.is_gm() THEN RETURN NEW; END IF;
  IF NEW.status <> 'Selesai' OR OLD.status = 'Selesai' THEN RETURN NEW; END IF;
  IF NEW.produk_json IS NULL OR jsonb_typeof(NEW.produk_json) <> 'array' THEN RETURN NEW; END IF;
  FOR item IN SELECT * FROM jsonb_array_elements(NEW.produk_json) LOOP
    CONTINUE WHEN item->>'source' = 'konsi';        -- barang titipan outlet, bukan gudang
    v_nama := btrim(item->>'nama');
    v_sisa := COALESCE(NULLIF(item->>'qty','')::int, 0);
    CONTINUE WHEN COALESCE(v_nama,'') = '' OR v_sisa <= 0;
    IF NULLIF(item->>'product_id','') IS NULL THEN
      UPDATE public.products SET stok = GREATEST(0, COALESCE(stok,0) - v_sisa)
       WHERE id = (SELECT id FROM public.products WHERE lower(nama) = lower(v_nama) ORDER BY id LIMIT 1);
    END IF;
    FOR b IN SELECT id, jumlah_sisa FROM public.batches
              WHERE status = 'Aktif' AND lower(produk_nama) = lower(v_nama) AND jumlah_sisa > 0
              ORDER BY tanggal_masuk, id FOR UPDATE
    LOOP
      EXIT WHEN v_sisa <= 0;
      v_ambil := LEAST(b.jumlah_sisa, v_sisa);
      UPDATE public.batches SET jumlah_sisa = b.jumlah_sisa - v_ambil,
             status = CASE WHEN b.jumlah_sisa - v_ambil <= 0 THEN 'Habis' ELSE 'Aktif' END
       WHERE id = b.id;
      v_sisa := v_sisa - v_ambil;
    END LOOP;
  END LOOP;
  RETURN NEW;
END $$;
REVOKE EXECUTE ON FUNCTION public.orders_batch_fifo_staf() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS trg_orders_batch_fifo_staf ON public.orders;
CREATE TRIGGER trg_orders_batch_fifo_staf AFTER UPDATE OF status ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.orders_batch_fifo_staf();

COMMIT;

-- ═══ ROLLBACK (kalau ada yang macet, jalanin ini) ═══
-- DO $$ DECLARE r record; BEGIN
--   FOR r IN SELECT tgname, tgrelid::regclass AS t FROM pg_trigger
--             WHERE tgname IN ('trg_jaga_akses','trg_jaga_po_received','trg_jaga_config','trg_orders_batch_fifo_staf')
--   LOOP EXECUTE format('DROP TRIGGER %I ON %s', r.tgname, r.t); END LOOP;
--   FOR r IN SELECT policyname, tablename FROM pg_policies WHERE schemaname='public'
--             AND policyname IN ('akun aktif saja','rahasia gm saja')
--   LOOP EXECUTE format('DROP POLICY %I ON public.%I', r.policyname, r.tablename); END LOOP;
-- END $$;
