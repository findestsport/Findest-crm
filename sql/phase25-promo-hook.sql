-- phase25 — Hook pembuka promo (storytelling) per channel
-- Applied via Supabase migration: promo_hook
--
-- Template hook disimpan per channel (config promo_hook_konsi / promo_hook_bp) dengan
-- placeholder yang diisi SERVER dari data promo asli, jadi angka di hook selalu sama
-- dengan flyer & broadcast (anti-rugi: gak ada angka diketik manual):
--   {judul}      judul promo
--   {jagoan}     produk dgn diskon % terbesar (sama kayak hero flyer); fallback bundle
--   {hemat}      hemat Rp produk jagoan        -> "Rp 116.000"
--   {diskon}     diskon % produk jagoan        -> "29%"
--   {sampai}     tanggal berlaku               -> "31 Desember 2026"
--   {sisa_hari}  sisa hari termasuk hari ini   -> "27"
-- Kalau ada placeholder yang gak bisa diisi (mis. {sampai} tapi tanggal kosong),
-- hook GAK ditampilkan sama sekali (daripada muncul setengah jadi).
--
-- Dipakai di: baris pertama broadcast WA (biar kebaca di notif), hero promo.html,
-- dan Data Poster (bahan Canva).

INSERT INTO public.config(key,value) VALUES ('promo_hook_konsi',''),('promo_hook_bp','')
ON CONFLICT(key) DO NOTHING;

CREATE OR REPLACE FUNCTION public._promo_hook_render(p_channel text, p_tpl text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
DECLARE t text := btrim(COALESCE(p_tpl,'')); title text; until_d date;
  j_nama text; j_hemat bigint; j_pct int;
BEGIN
  IF t = '' THEN RETURN NULL; END IF;
  title := COALESCE((SELECT NULLIF(value,'') FROM config WHERE key='promo_title'),'Promo Spesial');
  SELECT NULLIF(value,'')::date INTO until_d FROM config WHERE key='promo_until';

  -- jagoan = diskon % (dibulatkan) terbesar, tie -> hemat Rp terbesar (= aturan hero flyer)
  SELECT g.nama, g.hemat, round(g.hemat*100.0/g.harga_normal)::int
    INTO j_nama, j_hemat, j_pct
  FROM public.get_promo(p_channel) g WHERE g.harga_normal > 0
  ORDER BY round(g.hemat*100.0/g.harga_normal) DESC, g.hemat DESC, g.nama LIMIT 1;
  IF j_nama IS NULL THEN
    SELECT b->>'nama', (b->>'hemat')::bigint,
           round((b->>'hemat')::numeric*100/NULLIF((b->>'total_normal')::numeric,0))::int
      INTO j_nama, j_hemat, j_pct
    FROM jsonb_array_elements(public.get_promo_bundles(p_channel)) b
    WHERE (b->>'total_normal')::numeric > 0
    ORDER BY round((b->>'hemat')::numeric*100/(b->>'total_normal')::numeric) DESC,
             (b->>'hemat')::numeric DESC LIMIT 1;
  END IF;

  t := replace(t, '{judul}', title);
  IF j_nama IS NOT NULL THEN
    t := replace(t, '{jagoan}', j_nama);
    t := replace(t, '{hemat}', public._rp(j_hemat));
    t := replace(t, '{diskon}', j_pct::text || '%');
  END IF;
  IF until_d IS NOT NULL AND until_d >= CURRENT_DATE THEN
    t := replace(t, '{sampai}', public._tgl_id(until_d));
    t := replace(t, '{sisa_hari}', (until_d - CURRENT_DATE + 1)::text);
  END IF;
  IF t ~ '\{[a-z_]+\}' THEN RETURN NULL; END IF;
  RETURN t;
END $function$;

-- Publik (promo.html) — cuma baca hook yg udah jadi.
CREATE OR REPLACE FUNCTION public.get_promo_hook(p_channel text)
RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS $function$
  SELECT public._promo_hook_render(p_channel,
    (SELECT value FROM config WHERE key = CASE WHEN lower(p_channel) IN ('konsi','konsinyasi')
                                              THEN 'promo_hook_konsi' ELSE 'promo_hook_bp' END));
$function$;

-- Admin: preview template sebelum disimpan (pakai renderer yang sama persis).
CREATE OR REPLACE FUNCTION public.preview_promo_hook(p_channel text, p_tpl text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
DECLARE t text := btrim(COALESCE(p_tpl,'')); bad text[]; txt text; reason text; until_d date;
BEGIN
  IF t = '' THEN RETURN jsonb_build_object('ok',true,'text',NULL,'reason','Kosong = gak pakai hook'); END IF;
  SELECT array_agg(DISTINCT m[1]) INTO bad FROM regexp_matches(t,'\{([a-z_]+)\}','g') m
  WHERE m[1] NOT IN ('judul','jagoan','hemat','diskon','sampai','sisa_hari');
  IF bad IS NOT NULL THEN
    RETURN jsonb_build_object('ok',false,'error','Placeholder gak dikenal: {'||array_to_string(bad,'}, {')||'}');
  END IF;
  txt := public._promo_hook_render(p_channel, t);
  IF txt IS NULL THEN
    SELECT NULLIF(value,'')::date INTO until_d FROM config WHERE key='promo_until';
    IF t ~ '\{(sampai|sisa_hari)\}' AND (until_d IS NULL OR until_d < CURRENT_DATE) THEN
      reason := 'Tanggal "Berlaku s/d" belum di-set / udah lewat, jadi hook ini gak bakal tampil.';
    ELSE
      reason := 'Belum ada promo aktif di channel ini, jadi hook ini gak bakal tampil.';
    END IF;
  END IF;
  RETURN jsonb_build_object('ok',true,'text',txt,'reason',reason);
END $function$;

-- Admin: simpan template per channel.
CREATE OR REPLACE FUNCTION public.set_promo_hook(p_channel text, p_tpl text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $function$
DECLARE t text := btrim(regexp_replace(COALESCE(p_tpl,''), '\s+', ' ', 'g')); pv jsonb; k text;
BEGIN
  IF length(t) > 200 THEN RETURN jsonb_build_object('ok',false,'error','Hook kepanjangan (maks 200 huruf)'); END IF;
  IF t ~ '[*~]' THEN RETURN jsonb_build_object('ok',false,'error','Gak usah pakai * atau ~ — format tebalnya otomatis'); END IF;
  pv := public.preview_promo_hook(p_channel, t);
  IF NOT (pv->>'ok')::boolean THEN RETURN pv; END IF;
  k := CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN 'promo_hook_konsi' ELSE 'promo_hook_bp' END;
  INSERT INTO public.config(key,value) VALUES (k, t) ON CONFLICT(key) DO UPDATE SET value=EXCLUDED.value;
  RETURN jsonb_build_object('ok',true,'hook',t,'text',pv->'text','reason',pv->'reason');
END $function$;

-- get_promo_meta: + template mentah per channel (buat form CRM)
CREATE OR REPLACE FUNCTION public.get_promo_meta()
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS $function$
  SELECT jsonb_build_object(
    'title', COALESCE((SELECT NULLIF(value,'') FROM config WHERE key='promo_title'),'Promo Spesial'),
    'note', (SELECT value FROM config WHERE key='promo_note'),
    'theme', COALESCE((SELECT NULLIF(value,'') FROM config WHERE key='promo_theme'),'default'),
    'until', (SELECT NULLIF(value,'') FROM config WHERE key='promo_until'),
    'until_txt', (SELECT CASE WHEN NULLIF(value,'') IS NOT NULL THEN public._tgl_id(value::date) END FROM config WHERE key='promo_until'),
    'floor_pct', COALESCE((SELECT NULLIF(value,'')::numeric FROM config WHERE key='promo_floor_pct'),5),
    'round', COALESCE((SELECT NULLIF(value,'')::numeric FROM config WHERE key='pl_round'),500),
    'hook_konsi', COALESCE((SELECT value FROM config WHERE key='promo_hook_konsi'),''),
    'hook_bp', COALESCE((SELECT value FROM config WHERE key='promo_hook_bp'),''),
    'n_konsi', (SELECT count(*) FROM products WHERE status='Aktif' AND COALESCE(hpp,0)>0 AND promo_konsi IS NOT NULL),
    'n_bp', (SELECT count(*) FROM products WHERE status='Aktif' AND COALESCE(hpp,0)>0 AND promo_bp IS NOT NULL),
    'n_konsi_cust', (SELECT count(*) FROM customers WHERE sistem='Konsinyasi' AND regexp_replace(COALESCE(wa,''),'[^0-9]','','g')<>''),
    'n_bp_cust', (SELECT count(*) FROM customers WHERE sistem='Beli Putus' AND regexp_replace(COALESCE(wa,''),'[^0-9]','','g')<>'')
  );
$function$;

-- broadcast_promo: hook jadi baris PERTAMA (kebaca di preview notif WA)
CREATE OR REPLACE FUNCTION public.broadcast_promo(p_channel text, p_link text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions' AS $function$
DECLARE ch_label text; targets text; total int; token text; enabled text; msg text; req_id bigint;
  nl text := chr(10); title text; until_txt text; items text; n_items int; until_d date;
  bundles_txt text; n_bundles int; hook text;
BEGIN
  ch_label := CASE WHEN lower(p_channel) IN ('konsi','konsinyasi') THEN 'Konsinyasi' ELSE 'Beli Putus' END;
  IF COALESCE(p_link,'')='' THEN RETURN jsonb_build_object('ok',false,'error','Link promo kosong'); END IF;
  SELECT value INTO enabled FROM public.config WHERE key='fonnte_enabled';
  IF enabled IS NULL OR enabled<>'true' THEN RETURN jsonb_build_object('ok',false,'error','Fonnte belum di-enable'); END IF;
  SELECT value INTO token FROM public.config WHERE key='fonnte_token';
  IF token IS NULL OR token='' THEN RETURN jsonb_build_object('ok',false,'error','Fonnte token belum di-set'); END IF;

  SELECT string_agg(num,','), count(*) INTO targets, total FROM (
    SELECT DISTINCT regexp_replace(wa,'[^0-9]','','g') AS num FROM public.customers
    WHERE sistem=ch_label AND regexp_replace(COALESCE(wa,''),'[^0-9]','','g')<>'' ) t;
  IF COALESCE(total,0)=0 THEN RETURN jsonb_build_object('ok',false,'error','Ga ada customer '||ch_label||' yang punya WA'); END IF;

  title := COALESCE((SELECT NULLIF(value,'') FROM public.config WHERE key='promo_title'),'Promo Spesial');
  SELECT NULLIF(value,'')::date INTO until_d FROM public.config WHERE key='promo_until';
  IF until_d IS NOT NULL THEN until_txt := public._tgl_id(until_d); END IF;
  hook := public.get_promo_hook(p_channel);

  SELECT string_agg(line, nl), count(*) INTO items, n_items FROM (
    SELECT '*'||nama||'*'||nl||'~'||public._rp(harga_normal)||'~ → *'||public._rp(harga_promo)||'*  (hemat '||public._rp(hemat)||')' AS line
    FROM public.get_promo(p_channel) LIMIT 30 ) q;
  bundles_txt := public._promo_bundles_text(p_channel);
  n_bundles := jsonb_array_length(public.get_promo_bundles(p_channel));
  IF COALESCE(n_items,0)=0 AND COALESCE(n_bundles,0)=0 THEN
    RETURN jsonb_build_object('ok',false,'error','Belum ada produk/bundle promo buat '||ch_label||'. Set harga promo atau bikin bundle dulu.'); END IF;

  msg := CASE WHEN hook IS NOT NULL THEN '*'||hook||'*'||nl||nl ELSE '' END ||
         '🔥 *'||title||'* — FINDEST SPORT' || nl ||
         CASE WHEN until_txt IS NOT NULL THEN '🗓️ Berlaku s/d *'||until_txt||'*'||nl ELSE '' END || nl ||
         CASE WHEN COALESCE(n_items,0)>0 THEN items||nl||nl ELSE '' END ||
         CASE WHEN COALESCE(n_bundles,0)>0 THEN '🎁 *PAKET SPESIAL:*'||nl||nl||bundles_txt||nl||nl ELSE '' END ||
         '👉 Pesan sekarang: '||p_link || nl || nl ||
         '_Stok terbatas selama persediaan masih ada. Mau order? Langsung bales WA ini ya_ 🙌';

  SELECT net.http_post(
    url := 'https://api.fonnte.com/send',
    headers := jsonb_build_object('Authorization', token, 'Content-Type','application/json'),
    body := jsonb_build_object('target', targets, 'message', msg, 'countryCode','62')
  ) INTO req_id;
  RETURN jsonb_build_object('ok',true,'phase','queued','req_id',req_id,'total',total,'channel',ch_label,'n_items',COALESCE(n_items,0),'n_bundles',COALESCE(n_bundles,0));
END $function$;

CREATE OR REPLACE FUNCTION public.test_broadcast_promo(p_channel text, p_link text, p_number text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'extensions' AS $function$
DECLARE num text; token text; enabled text; msg text; req_id bigint; nl text := chr(10);
  title text; until_txt text; items text; n_items int; until_d date; bundles_txt text; n_bundles int; hook text;
BEGIN
  num := regexp_replace(COALESCE(p_number,''),'[^0-9]','','g');
  IF num='' THEN RETURN jsonb_build_object('ok',false,'error','Nomor test kosong / ga valid'); END IF;
  IF COALESCE(p_link,'')='' THEN RETURN jsonb_build_object('ok',false,'error','Link kosong'); END IF;
  SELECT value INTO enabled FROM public.config WHERE key='fonnte_enabled';
  IF enabled IS NULL OR enabled<>'true' THEN RETURN jsonb_build_object('ok',false,'error','Fonnte belum di-enable'); END IF;
  SELECT value INTO token FROM public.config WHERE key='fonnte_token';
  IF token IS NULL OR token='' THEN RETURN jsonb_build_object('ok',false,'error','Fonnte token belum di-set'); END IF;

  title := COALESCE((SELECT NULLIF(value,'') FROM public.config WHERE key='promo_title'),'Promo Spesial');
  SELECT NULLIF(value,'')::date INTO until_d FROM public.config WHERE key='promo_until';
  IF until_d IS NOT NULL THEN until_txt := public._tgl_id(until_d); END IF;
  hook := public.get_promo_hook(p_channel);

  SELECT string_agg(line, nl), count(*) INTO items, n_items FROM (
    SELECT '*'||nama||'*'||nl||'~'||public._rp(harga_normal)||'~ → *'||public._rp(harga_promo)||'*  (hemat '||public._rp(hemat)||')' AS line
    FROM public.get_promo(p_channel) LIMIT 30 ) q;
  bundles_txt := public._promo_bundles_text(p_channel);
  n_bundles := jsonb_array_length(public.get_promo_bundles(p_channel));
  IF COALESCE(n_items,0)=0 AND COALESCE(n_bundles,0)=0 THEN
    RETURN jsonb_build_object('ok',false,'error','Belum ada produk/bundle promo buat channel ini. Set harga promo atau bikin bundle dulu.'); END IF;

  msg := '🧪 *[PESAN TEST]*' || nl || nl ||
         CASE WHEN hook IS NOT NULL THEN '*'||hook||'*'||nl||nl ELSE '' END ||
         '🔥 *'||title||'* — FINDEST SPORT' || nl ||
         CASE WHEN until_txt IS NOT NULL THEN '🗓️ Berlaku s/d *'||until_txt||'*'||nl ELSE '' END || nl ||
         CASE WHEN COALESCE(n_items,0)>0 THEN items||nl||nl ELSE '' END ||
         CASE WHEN COALESCE(n_bundles,0)>0 THEN '🎁 *PAKET SPESIAL:*'||nl||nl||bundles_txt||nl||nl ELSE '' END ||
         '👉 Pesan sekarang: '||p_link || nl || nl ||
         '_Stok terbatas selama persediaan masih ada._ 🙌';

  SELECT net.http_post(
    url := 'https://api.fonnte.com/send',
    headers := jsonb_build_object('Authorization', token, 'Content-Type','application/json'),
    body := jsonb_build_object('target', num, 'message', msg, 'countryCode','62')
  ) INTO req_id;
  RETURN jsonb_build_object('ok',true,'phase','queued','req_id',req_id,'number',num);
END $function$;

-- Hak akses: cuma get_promo_hook yang publik; sisanya admin (login CRM) aja.
REVOKE EXECUTE ON FUNCTION public._promo_hook_render(text,text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.preview_promo_hook(text,text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.set_promo_hook(text,text)     FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public._promo_hook_render(text,text) TO authenticated, service_role;
GRANT  EXECUTE ON FUNCTION public.preview_promo_hook(text,text) TO authenticated, service_role;
GRANT  EXECUTE ON FUNCTION public.set_promo_hook(text,text)     TO authenticated, service_role;
GRANT  EXECUTE ON FUNCTION public.get_promo_hook(text)          TO anon, authenticated, service_role;
-- (broadcast_promo / test_broadcast_promo: CREATE OR REPLACE mempertahankan grant
--  hasil phase25-lock-admin-rpcs — tetap authenticated only.)
