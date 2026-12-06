-- ═══════════════════════════════════════════════════════════════
-- Phase 26 — Sales: tutup order publik + kunci data customer dari anon
--
-- Aturan Finance & Order 2027 (CLAUDE.md §10): order lewat Catalog QR dan
-- order.html DITUTUP. Order cuma lewat CRM (Sales → Orders / Konsinyasi).
--
-- Sebelumnya anon key (publik, ada di semua halaman publik) bisa:
--   • INSERT order (policy customer_app_insert)
--   • baca semua order catalog termasuk catatan berisi WA + alamat pembeli
--     (policy customer_app_read_catalog_orders)
--   • baca semua customer aktif lengkap: WA, alamat, PIC, omzet, markup
--   • (dari grant) insert/update/delete customers sejauh policy ngizinin
--
-- Sesudah ini:
--   • anon: TIDAK ada akses ke tabel orders sama sekali.
--   • anon: cuma SELECT kolom id, nama, tipe, sistem, status dari customers
--     (policy customer_app_read_customers tetap: status = 'Aktif').
--     Dipakai catalog.html (?c=<id> → pilih harga channel), qr-generator.html,
--     investor.html.
--   • admin-orders.html dipensiunkan (dulu pakai anon → tombol status gak
--     pernah kesimpen). Semua order diurus di CRM.
--
-- Trigger orders (faktur, stok, konsi, notif WA) gak diubah.
-- Urutan deploy: merge halaman dulu (catalog baru gak butuh kolom yg ditutup),
-- baru jalanin migrasi ini.
-- ═══════════════════════════════════════════════════════════════

-- 1) orders: tutup jalur anon
DROP POLICY IF EXISTS customer_app_insert ON public.orders;
DROP POLICY IF EXISTS customer_app_read_catalog_orders ON public.orders;
REVOKE ALL ON public.orders FROM anon;

-- 2) customers: anon cuma kolom non-sensitif
REVOKE ALL ON public.customers FROM anon;
GRANT SELECT (id, nama, tipe, sistem, status) ON public.customers TO anon;

-- 3) Verifikasi
SELECT 'orders anon policies' AS cek, count(*)::text AS hasil
  FROM pg_policies WHERE schemaname='public' AND tablename='orders' AND 'anon' = ANY(roles)
UNION ALL
SELECT 'orders anon grants', coalesce(string_agg(privilege_type, ','), '(none)')
  FROM information_schema.role_table_grants WHERE table_schema='public' AND table_name='orders' AND grantee='anon'
UNION ALL
SELECT 'customers anon columns', coalesce(string_agg(column_name, ',' ORDER BY column_name), '(none)')
  FROM information_schema.column_privileges WHERE table_schema='public' AND table_name='customers' AND grantee='anon' AND privilege_type='SELECT';
