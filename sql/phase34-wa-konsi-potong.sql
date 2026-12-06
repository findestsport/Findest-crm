-- Phase 34 (applied 6 Dec 2026 via Supabase MCP): WA konsi bot can cut / undo konsinyasi stock.
-- Tables wa_group_outlet / wa_konsi_inbox / wa_konsi_transaksi come from phase 29.

alter table wa_konsi_transaksi add column if not exists alokasi jsonb;
alter table wa_konsi_transaksi add column if not exists dipotong_oleh text;
alter table wa_konsi_transaksi add column if not exists dibatalkan_oleh text;
alter table wa_konsi_transaksi add column if not exists auto_ok boolean;  -- 34b

insert into config(key, value, label)
select 'wa_konsi_auto_potong','false','Bot WA konsi: potong stok otomatis (true/false)'
where not exists (select 1 from config where key='wa_konsi_auto_potong');

-- Cut stock for one WA transaction. FIFO: chosen row first, then other active rows of the same outlet+produk by tgl_titip.
create or replace function wa_konsi_potong(p_id bigint, p_oleh text default 'bot')
returns jsonb language plpgsql security definer set search_path=public as $$
declare t wa_konsi_transaksi; k konsinyasi; r record; sisa_butuh int; ambil int; alok jsonb := '[]'::jsonb; total_sisa int;
begin
  select * into t from wa_konsi_transaksi where id=p_id for update;
  if not found then raise exception 'transaksi % tidak ada', p_id; end if;
  if t.status not in ('bayangan','review') then raise exception 'status % tidak bisa dipotong', t.status; end if;
  if t.konsi_id is null or coalesce(t.qty,0) <= 0 then raise exception 'produk/qty kosong'; end if;
  select * into k from konsinyasi where id=t.konsi_id;
  select coalesce(sum(qty_titip-qty_terjual-qty_retur),0) into total_sisa from konsinyasi
   where outlet=k.outlet and produk=k.produk and status='Aktif';
  if total_sisa < t.qty then raise exception 'stok kurang: sisa % < qty %', total_sisa, t.qty; end if;
  sisa_butuh := t.qty;
  for r in select id, qty_titip-qty_terjual-qty_retur as sisa from konsinyasi
           where outlet=k.outlet and produk=k.produk and status='Aktif' and qty_titip-qty_terjual-qty_retur > 0
           order by (id=t.konsi_id) desc, tgl_titip, id for update loop
    exit when sisa_butuh <= 0;
    ambil := least(r.sisa, sisa_butuh);
    update konsinyasi set qty_terjual = qty_terjual + ambil where id=r.id;
    alok := alok || jsonb_build_object('konsi_id', r.id, 'qty', ambil);
    sisa_butuh := sisa_butuh - ambil;
  end loop;
  update wa_konsi_transaksi set status='dipotong', dipotong_at=now(), dipotong_oleh=p_oleh, alokasi=alok where id=p_id;
  return alok;
end $$;

-- Undo. If not yet cut, just mark dibatalkan.
create or replace function wa_konsi_batal(p_id bigint, p_oleh text default null)
returns void language plpgsql security definer set search_path=public as $$
declare t wa_konsi_transaksi; a jsonb;
begin
  select * into t from wa_konsi_transaksi where id=p_id for update;
  if not found then raise exception 'transaksi % tidak ada', p_id; end if;
  if t.status = 'dibatalkan' then return; end if;
  if t.status = 'dipotong' then
    for a in select * from jsonb_array_elements(coalesce(t.alokasi,'[]'::jsonb)) loop
      update konsinyasi set qty_terjual = greatest(0, qty_terjual - (a->>'qty')::int) where id=(a->>'konsi_id')::bigint;
    end loop;
  end if;
  update wa_konsi_transaksi set status='dibatalkan', dibatalkan_at=now(), dibatalkan_oleh=coalesce(p_oleh, auth.email(), 'manual') where id=p_id;
end $$;

revoke all on function wa_konsi_potong(bigint,text) from public, anon;
revoke all on function wa_konsi_batal(bigint,text) from public, anon;
grant execute on function wa_konsi_potong(bigint,text) to authenticated, service_role;
grant execute on function wa_konsi_batal(bigint,text) to authenticated, service_role;

-- 34c: logged-in CRM users can view report photos (signed URLs)
create policy wa_konsi_select on storage.objects for select to authenticated using (bucket_id = 'wa-konsi');
