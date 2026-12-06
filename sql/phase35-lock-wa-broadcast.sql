-- phase35: kunci broadcast WA massal (promo + pricelist) sampai ada aturan opt-in customer.
-- Sudah di-apply via Supabase MCP (migration phase_lock_wa_broadcast, 6 Des 2026).
-- Body asli tidak diubah: di-rename jadi _impl (tidak bisa dipanggil authenticated/anon),
-- wrapper publik menolak kecuali config broadcast_wa_unlocked = 'true'.
-- Buka kunci: update config set value='true' where key='broadcast_wa_unlocked';  (butuh OK owner)
-- test_broadcast_* (kirim ke 1 nomor admin) tidak dikunci.

insert into public.config(key,value) values ('broadcast_wa_unlocked','false')
  on conflict (key) do update set value='false';

alter function public.broadcast_promo(text,text) rename to _broadcast_promo_impl;
alter function public.broadcast_pricelist(text,text) rename to _broadcast_pricelist_impl;
revoke execute on function public._broadcast_promo_impl(text,text) from public, anon, authenticated;
revoke execute on function public._broadcast_pricelist_impl(text,text) from public, anon, authenticated;

create function public.broadcast_promo(p_channel text, p_link text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $$
begin
  if coalesce((select value from public.config where key='broadcast_wa_unlocked'),'false') <> 'true' then
    return jsonb_build_object('ok',false,'locked',true,'error','Broadcast WA dikunci sementara sampai ada aturan opt-in customer. Hubungi owner.');
  end if;
  return public._broadcast_promo_impl(p_channel, p_link);
end $$;

create function public.broadcast_pricelist(p_channel text, p_link text)
returns jsonb language plpgsql security definer set search_path to 'public','extensions' as $$
begin
  if coalesce((select value from public.config where key='broadcast_wa_unlocked'),'false') <> 'true' then
    return jsonb_build_object('ok',false,'locked',true,'error','Broadcast WA dikunci sementara sampai ada aturan opt-in customer. Hubungi owner.');
  end if;
  return public._broadcast_pricelist_impl(p_channel, p_link);
end $$;

revoke execute on function public.broadcast_promo(text,text) from public, anon;
revoke execute on function public.broadcast_pricelist(text,text) from public, anon;
grant execute on function public.broadcast_promo(text,text) to authenticated, service_role;
grant execute on function public.broadcast_pricelist(text,text) to authenticated, service_role;
