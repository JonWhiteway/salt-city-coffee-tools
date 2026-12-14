-- ---------- helpers ----------
create or replace function public.mk_location_id() returns uuid language sql stable security definer set search_path = public as $$
  select id from public.locations where name = 'Market' order by created_at limit 1
$$;
create or replace function public.mk_can_edit() returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(public.mb_is_exec() or public.can_manage_location(public.mk_location_id()), false)
$$;
create or replace function public.mk_setting(p_key text) returns jsonb language sql stable security definer set search_path = public as $$
  select value from mk_settings where key = p_key
$$;
create or replace function public.mk_num(p_key text, p_default numeric default 0) returns numeric language sql stable security definer set search_path = public as $$
  select coalesce((select (value #>> '{}')::numeric from mk_settings where key = p_key), p_default)
$$;
create or replace function public.mk_txt(p_key text, p_default text default '') returns text language sql stable security definer set search_path = public as $$
  select coalesce((select value #>> '{}' from mk_settings where key = p_key), p_default)
$$;
create or replace function public.mk_bool(p_key text) returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select (value #>> '{}')::boolean from mk_settings where key = p_key), false)
$$;
create or replace function public.mk_check_secret(p text) returns void language plpgsql stable security definer set search_path = public as $$
begin
  if p is null or not exists (select 1 from internal_job_secrets where name = 'market_events' and secret = p) then
    raise exception 'Bad secret' using errcode = '28000';
  end if;
end $$;
-- Fri/Sat nights are priced as weekend
create or replace function public.mk_is_weekend(d date) returns boolean language sql immutable as $$
  select extract(isodow from d) in (5, 6)
$$;

-- ---------- quote lines ----------
create or replace function public.mk_item_line(p_key text, p_qty numeric default 1, p_detail text default null) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('kind', case when category in ('tables','buyout','coffee') then 'package' else 'addon' end,
    'item', key, 'label', name, 'detail', coalesce(p_detail, detail), 'qty', p_qty, 'unit_price', unit_price, 'taxable', taxable)
  from mk_items where key = p_key and active
$$;

create or replace function public.mk_build_lines(p_inquiry uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare i market_event_inquiries; g int; lines jsonb := '[]'; hrs numeric; wk boolean; k text; rem int; n50 int; c record; p record; l jsonb;
begin
  select * into i from market_event_inquiries where id = p_inquiry;
  g := mb_guest_count(i.headcount);
  hrs := mb_hours(i.service_start, i.service_end);
  wk := mk_is_weekend(i.event_date);
  if i.event_type = 'Full bar buyout' then
    l := mk_item_line(case when wk then 'buyout_fri_sat' else 'buyout_sun_thu' end, 1,
      'The bar is yours for the night' || coalesce(' (' || i.timeframe || ')', '') || '. Prepaid drink minimum, put toward your guests'' drinks.');
    if l is not null then lines := lines || jsonb_build_array(l); end if;
  elsif i.event_type = 'Reserved tables' then
    k := case when wk then 'tables_fri_sat' else 'tables_sun_thu' end;
    l := mk_item_line(k, coalesce(nullif(trim_scale(ceil(coalesce(hrs, 2) * 2) / 2.0), 0), 2),
      'Tables and couches for about ' || mk_num('tables_capacity', 25)::int || ' guests' || coalesce(', ' || i.timeframe, ''));
    if l is not null then lines := lines || jsonb_build_array(l); end if;
  elsif i.event_type = 'Coffee catering' then
    -- cover the headcount with the fewest packages: as many 50s as needed, then the smallest that covers the rest
    n50 := greatest(coalesce(g, 30) - 1, 0) / 50;
    rem := coalesce(g, 30) - n50 * 50;
    if n50 > 0 then
      select * into c from mk_items where category = 'coffee' and active order by max_guests desc limit 1;
      if c.key is not null then lines := lines || jsonb_build_array(mk_item_line(c.key, n50)); end if;
    end if;
    if rem > 0 then
      select * into c from mk_items where category = 'coffee' and active and max_guests >= rem order by max_guests limit 1;
      if c.key is not null then lines := lines || jsonb_build_array(mk_item_line(c.key, 1)); end if;
    end if;
  else
    lines := lines || jsonb_build_array(jsonb_build_object('kind','package','label', coalesce(nullif(i.event_type_other,''), i.event_type),
      'detail', 'Set the price for this event', 'qty', 1, 'unit_price', 0, 'taxable', true));
  end if;
  if i.wants_tea then
    l := mk_item_line('tea', 1); if l is not null then lines := lines || jsonb_build_array(l); end if;
  end if;
  if coalesce(i.pastries, 0) > 0 then
    select * into p from mk_items where category = 'pastries' and active and max_guests >= i.pastries order by max_guests limit 1;
    if p.key is null then select * into p from mk_items where category = 'pastries' and active order by max_guests desc limit 1; end if;
    if p.key is not null then lines := lines || jsonb_build_array(mk_item_line(p.key, 1)); end if;
  end if;
  return lines;
end $$;

create or replace function public.mk_line_defaults(l jsonb) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare amt numeric;
begin
  amt := round(coalesce((l->>'qty')::numeric, 1) * coalesce((l->>'unit_price')::numeric, 0), 2);
  return l || jsonb_build_object('kind', coalesce(l->>'kind', 'custom'), 'amount', amt)
           || case when l ? 'taxable' then '{}'::jsonb else jsonb_build_object('taxable', true) end
           || case when l ? 'gratuity' then '{}'::jsonb else jsonb_build_object('gratuity', mk_num('gratuity_pct', 0) > 0 and coalesce(l->>'kind','custom') in ('package','addon','discount')) end;
end $$;

create or replace function public.mk_quote_totals(p_lines jsonb, p_tax_exempt boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare l jsonb; lines jsonb := '[]'; sub numeric := 0; txb numeric := 0; grb numeric := 0; tax numeric; gr numeric; tot numeric; dep numeric;
begin
  for l in select * from jsonb_array_elements(coalesce(p_lines, '[]')) loop
    l := mk_line_defaults(l);
    lines := lines || jsonb_build_array(l);
    sub := sub + (l->>'amount')::numeric;
    if (l->>'taxable')::boolean then txb := txb + (l->>'amount')::numeric; end if;
    if (l->>'gratuity')::boolean then grb := grb + (l->>'amount')::numeric; end if;
  end loop;
  tax := case when p_tax_exempt then 0 else round(txb * mk_num('tax_rate', 0.08), 2) end;
  gr := round(grb * mk_num('gratuity_pct', 0), 2);
  tot := round(sub + tax + gr, 2);
  dep := round(tot * mk_num('deposit_pct', 0.5), 2);
  return jsonb_build_object('lines', lines, 'subtotal', round(sub, 2), 'taxable_subtotal', round(txb, 2), 'tax', tax,
    'gratuity_base', round(grb, 2), 'gratuity', gr, 'total', tot, 'deposit', dep, 'balance', tot - dep,
    'tax_rate', mk_num('tax_rate', 0.08), 'gratuity_pct', mk_num('gratuity_pct', 0), 'deposit_pct', mk_num('deposit_pct', 0.5));
end $$;

create or replace function public.mk_rules_snapshot() returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('settings', (select jsonb_object_agg(key, value) from mk_settings where key not like 'tpl_%' and key not like 'rules_%' and key not like 'terms_%'),
                            'items', (select jsonb_agg(jsonb_build_object('key', key, 'price', unit_price) order by sort) from mk_items where active),
                            'taken_at', now())
$$;

create or replace function public.mk_quote_flags(p_inquiry uuid, p_lines jsonb, p_tax_exempt boolean default false) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare i market_event_inquiries; f jsonb := '[]'; g int; cap int := mk_num('tables_capacity', 25)::int; notice int := mk_num('min_notice_days', 14)::int;
        other record; prevq record; hasbuy boolean;
begin
  select * into i from market_event_inquiries where id = p_inquiry;
  if i.id is null then return f; end if;
  g := mb_guest_count(i.headcount);
  hasbuy := i.event_type = 'Full bar buyout';
  if g is null then f := f || jsonb_build_object('level','warn','title','Guest count unclear','detail','The form says "' || coalesce(i.headcount,'') || '". Confirm the number before sending.'); end if;
  if i.service_start is null then f := f || jsonb_build_object('level','warn','title','Time not understood','detail','"' || coalesce(i.timeframe,'') || '" could not be read. Set the start and end time on the event.'); end if;
  if i.event_date < current_date then f := f || jsonb_build_object('level','warn','title','Event date has passed','detail', to_char(i.event_date,'Mon DD, YYYY'));
  elsif i.event_date < current_date + notice then f := f || jsonb_build_object('level','warn','title','Short notice','detail','Event is in ' || (i.event_date - current_date) || ' days. Check staffing before quoting.'); end if;
  for other in select o.name, o.company, o.event_type, o.timeframe, o.status from market_event_inquiries o
               where o.id <> i.id and o.event_date = i.event_date and o.status in ('booked','quoted') loop
    if hasbuy or other.event_type = 'Full bar buyout' then
      f := f || jsonb_build_object('level','warn','title', case when other.status = 'booked' then 'Conflicts with a booked event' else 'Another quote out for this night' end,
        'detail', coalesce(other.company, other.name) || ': ' || other.event_type || coalesce(' · ' || other.timeframe, '') || '. A buyout closes the whole bar.');
    else
      f := f || jsonb_build_object('level','info','title', 'Also on this day', 'detail', coalesce(other.company, other.name) || ': ' || other.event_type || coalesce(' · ' || other.timeframe, '') || ' (' || other.status || ')');
    end if;
  end loop;
  if hasbuy then
    f := f || jsonb_build_object('level','warn','title','Set the drink minimum','detail','The draft uses the ' || case when mk_is_weekend(i.event_date) then 'Friday–Saturday' else 'Sunday–Thursday' end ||
      ' starting point. Adjust it for this night''s expected sales (usually $2,000 to $5,000).');
    if i.service_start is not null and (i.service_start < '17:00' and i.service_start > '04:00') then
      f := f || jsonb_build_object('level','info','title','Daytime buyout','detail','Buyouts are usually ' || mk_txt('buyout_typical_hours') || '. This one starts at ' || to_char(i.service_start, 'FMHH12:MI am') || '.');
    end if;
  end if;
  if i.event_type = 'Reserved tables' and g > cap then
    f := f || jsonb_build_object('level','warn','title','More guests than the section seats','detail', g || ' guests; the reserved section seats about ' || cap || '. Consider two sections or a buyout.');
  end if;
  if i.event_type = 'Reserved tables' and i.entertainment is not null and i.entertainment !~* '^(none|no|n/a)' then
    f := f || jsonb_build_object('level','warn','title','Asked about music or the projector','detail','They said: "' || i.entertainment || '". DJs, bands and the projector need a full buyout.');
  end if;
  if i.event_type = 'Coffee catering' and g > 50 then
    f := f || jsonb_build_object('level','info','title','Over 50 guests','detail','The draft combines packages to cover ' || g || ' guests. Check the community room fits them.');
  end if;
  if i.event_type in ('Class, tasting or pop-up','Other') or exists (select 1 from jsonb_array_elements(p_lines) l where coalesce((l->>'unit_price')::numeric,0) = 0 and l->>'kind' = 'package') then
    f := f || jsonb_build_object('level','warn','title','Needs a price','detail','There is no set price for this kind of event. Fill in the package line before sending.');
  end if;
  if i.food_plans is not null then
    f := f || jsonb_build_object('level','info','title','Food plans','detail', i.food_plans || ' (outside catering only outside food hall hours)');
  end if;
  if i.client_id is not null then
    select q.total, q.accepted_at, mi.event_date, mi.event_type into prevq from mk_quotes q join market_event_inquiries mi on mi.id = q.inquiry_id
      where mi.client_id = i.client_id and mi.id <> i.id and q.status = 'accepted' order by q.accepted_at desc limit 1;
    if prevq.total is not null then
      f := f || jsonb_build_object('level','info','title','Returning client','detail', prevq.event_type || ' on ' || to_char(prevq.event_date,'Mon DD, YYYY') || ' for $' || to_char(prevq.total,'FM999,990.00') || '.');
    end if;
  end if;
  return f;
end $$;

create or replace function public.mk_refresh_quote(p_quote uuid) returns void
language plpgsql security definer set search_path = public as $$
declare q mk_quotes; tot jsonb;
begin
  select * into q from mk_quotes where id = p_quote;
  tot := mk_quote_totals(q.lines, q.tax_exempt);
  update mk_quotes set lines = tot->'lines', subtotal = (tot->>'subtotal')::numeric, taxable_subtotal = (tot->>'taxable_subtotal')::numeric,
    tax = (tot->>'tax')::numeric, gratuity_base = (tot->>'gratuity_base')::numeric, gratuity = (tot->>'gratuity')::numeric,
    total = (tot->>'total')::numeric, deposit = (tot->>'deposit')::numeric, balance = (tot->>'balance')::numeric,
    flags = mk_quote_flags(q.inquiry_id, tot->'lines', q.tax_exempt), rules = mk_rules_snapshot(), updated_at = now()
  where id = p_quote;
  update market_event_inquiries set quote_amount = (tot->>'total')::numeric, updated_at = now() where id = q.inquiry_id and status in ('new','contacted','quoted');
end $$;

create or replace function public.mk_draft_quote(p_inquiry uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid; nv int; ex boolean;
begin
  if auth.uid() is not null and not mk_can_edit() then raise exception 'Not allowed' using errcode = '42501'; end if;
  select coalesce(max(version), 0) + 1 into nv from mk_quotes where inquiry_id = p_inquiry;
  select coalesce(c.tax_exempt, false) into ex from market_event_inquiries i left join mk_clients c on c.id = i.client_id where i.id = p_inquiry;
  update mk_quotes set status = 'superseded', updated_at = now() where inquiry_id = p_inquiry and status = 'draft';
  insert into mk_quotes (inquiry_id, version, lines, tax_exempt) values (p_inquiry, nv, mk_build_lines(p_inquiry), coalesce(ex, false)) returning id into v;
  perform mk_refresh_quote(v);
  return v;
end $$;

create or replace function public.mk_new_version(p_quote uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare q mk_quotes; v uuid; nv int;
begin
  if not mk_can_edit() then raise exception 'Not allowed' using errcode = '42501'; end if;
  select * into q from mk_quotes where id = p_quote;
  select max(version) + 1 into nv from mk_quotes where inquiry_id = q.inquiry_id;
  update mk_quotes set status = 'superseded', updated_at = now() where inquiry_id = q.inquiry_id and status in ('draft','sent');
  insert into mk_quotes (inquiry_id, version, lines, tax_exempt, custom_terms) values (q.inquiry_id, nv, q.lines, q.tax_exempt, q.custom_terms) returning id into v;
  perform mk_refresh_quote(v);
  return v;
end $$;

create or replace function public.mk_save_quote(p_quote uuid, p_lines jsonb, p_tax_exempt boolean, p_custom_terms text default null) returns mk_quotes
language plpgsql security definer set search_path = public as $$
declare q mk_quotes;
begin
  if not mk_can_edit() then raise exception 'Only the Market manager or the CBO, COO or CEO can edit quotes.' using errcode = '42501'; end if;
  select * into q from mk_quotes where id = p_quote;
  if q.status in ('accepted','superseded') then raise exception 'This quote is %; start a new version instead.', q.status; end if;
  update mk_quotes set lines = coalesce(p_lines, '[]'), tax_exempt = coalesce(p_tax_exempt, false), custom_terms = p_custom_terms, updated_by = current_staff_id() where id = p_quote;
  perform mk_refresh_quote(p_quote);
  select * into q from mk_quotes where id = p_quote;
  return q;
end $$;

-- ---------- emails ----------
create or replace function public.mk_merge(p_inquiry uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare i market_event_inquiries; q mk_quotes; base jsonb; lead text; site text := mk_txt('site_base'); tl text;
begin
  select * into i from market_event_inquiries where id = p_inquiry;
  select * into q from mk_quotes where inquiry_id = p_inquiry and status in ('accepted','sent','draft') order by (status = 'accepted') desc, (status = 'sent') desc, version desc limit 1;
  select name into lead from staff where id = i.event_lead_id;
  base := (select l from jsonb_array_elements(q.lines) l where l->>'kind' = 'package' limit 1);
  tl := case i.event_type
    when 'Full bar buyout' then 'Since this is a full buyout, the bar is yours for the night. You are welcome to come in an hour early to decorate, and to bring a DJ or band or use the projector.'
    when 'Reserved tables' then 'Your reserved section seats about ' || mk_num('tables_capacity', 25)::int || ' across tables and couches, and the rest of the bar stays open for your guests too.'
    when 'Coffee catering' then 'Coffee is set up in the community room with cream, sugar and cups.'
    else '' end;
  return jsonb_build_object(
    'first_name', split_part(trim(i.name), ' ', 1), 'name', i.name, 'company', coalesce(i.company, ''),
    'company_line', case when i.company is not null then ' (' || i.company || ')' else '' end,
    'client_email', coalesce(i.email, ''), 'client_phone', coalesce(i.phone, ''),
    'event_label', lower(case when i.event_type = 'Other' then coalesce(nullif(i.event_type_other, ''), 'event')
                              when i.event_type = 'Full bar buyout' then 'buyout' when i.event_type = 'Reserved tables' then 'gathering'
                              when i.event_type = 'Coffee catering' then 'event' else 'class or pop-up' end),
    'event_type', i.event_type,
    'event_date_long', to_char(i.event_date, 'FMDay, FMMonth FMDD, YYYY'),
    'timeframe', coalesce(case when i.service_start is not null then to_char(i.service_start, 'FMHH12:MI am') || '–' || to_char(i.service_end, 'FMHH12:MI am') end, i.timeframe, 'time to be confirmed'),
    'guests', coalesce(mb_guest_count(i.headcount)::text, i.headcount, ''),
    'package_name', coalesce(base->>'label', i.event_type),
    'total', '$' || to_char(q.total, 'FM999,990.00'), 'deposit', '$' || to_char(q.deposit, 'FM999,990.00'), 'balance', '$' || to_char(q.balance, 'FM999,990.00'),
    'deposit_due', to_char(coalesce(q.accepted_at, now())::date + mk_num('deposit_due_days', 7)::int, 'FMMonth FMDD'),
    'balance_due', to_char(i.event_date - mk_num('balance_due_days_before', 7)::int, 'FMMonth FMDD'),
    'quote_link', site || '/market-events-quote?t=' || q.public_token,
    'invoice_link', coalesce(i.invoice_url, 'link coming in the Square email'),
    'survey_link', site || '/market-events-feedback?t=' || i.survey_token,
    'desk_link', site || '/market-events-desk?id=' || i.id,
    'lead_line', case when lead is not null then split_part(lead, ' ', 1) || ' from our team will be looking after your event.' else '' end,
    'book_again_line', 'Planning another get-together? Reply to this email and we will hold your preferred date.',
    'type_line', tl,
    'contact_name', mk_txt('contact_name'), 'contact_phone', mk_txt('contact_phone'), 'venue_name', mk_txt('venue_name'));
end $$;

create or replace function public.mk_queue_email(p_inquiry uuid, p_to text, p_subject text, p_body text, p_purpose text default 'manual', p_quote uuid default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if not mk_can_edit() then raise exception 'Not allowed' using errcode = '42501'; end if;
  insert into mk_messages (inquiry_id, kind, status, purpose, to_email, from_email, subject, body_text, author_staff_id, meta)
  values (p_inquiry, 'email_out', 'queued', p_purpose, p_to, mk_txt('contact_email'), p_subject, p_body, current_staff_id(), jsonb_build_object('quote_id', p_quote))
  returning id into v;
  if p_quote is not null then
    update mk_quotes set status = 'sent', sent_at = now() where id = p_quote and status = 'draft';
    update market_event_inquiries set status = 'quoted', updated_at = now() where id = p_inquiry and status in ('new','contacted');
  end if;
  return v;
end $$;

create or replace function public.mk_schedule_followups(p_inquiry uuid) returns void
language plpgsql security definer set search_path = public as $$
declare i market_event_inquiries;
begin
  select * into i from market_event_inquiries where id = p_inquiry;
  delete from mk_messages where inquiry_id = p_inquiry and status = 'scheduled' and purpose in ('reminder_30','reminder_7','survey');
  if mk_bool('reminder_30_on') and i.event_date - 30 > current_date then
    insert into mk_messages (inquiry_id, kind, status, purpose, to_email, subject, send_after)
    values (p_inquiry, 'email_out', 'scheduled', 'reminder_30', i.email, '1-month reminder', ((i.event_date - 30) + time '09:30') at time zone 'America/New_York');
  end if;
  if mk_bool('reminder_7_on') and i.event_date - 7 > current_date then
    insert into mk_messages (inquiry_id, kind, status, purpose, to_email, subject, send_after)
    values (p_inquiry, 'email_out', 'scheduled', 'reminder_7', i.email, '1-week reminder', ((i.event_date - 7) + time '09:30') at time zone 'America/New_York');
  end if;
  if mk_bool('survey_on') then
    insert into mk_messages (inquiry_id, kind, status, purpose, to_email, subject, send_after)
    values (p_inquiry, 'email_out', 'scheduled', 'survey', i.email, 'Feedback survey', ((i.event_date + 1) + time '10:30') at time zone 'America/New_York');
  end if;
end $$;

-- Gmail bridge (Apps Script in the events contact's Gmail) ----------
create or replace function public.mk_mail_outbox(p_secret text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare m record; i market_event_inquiries; mg jsonb; out jsonb := '[]'; th text;
begin
  perform mk_check_secret(p_secret);
  update mk_messages set status = 'queued' where status = 'sending' and coalesce((meta->>'claimed_at')::timestamptz, created_at) < now() - interval '30 minutes';
  for m in select * from mk_messages where status = 'scheduled' and send_after <= now() for update skip locked loop
    select * into i from market_event_inquiries where id = m.inquiry_id;
    if i.status in ('lost','spam') or (m.purpose in ('reminder_30','reminder_7') and i.status <> 'booked')
       or (m.purpose = 'survey' and i.status not in ('booked','completed')) or i.email is null then
      update mk_messages set status = 'canceled', error = 'Event is ' || i.status where id = m.id;
      continue;
    end if;
    mg := mk_merge(i.id);
    update mk_messages set status = 'queued', to_email = i.email, from_email = mk_txt('contact_email'),
      subject = mb_render(mk_txt('tpl_' || m.purpose || '_subject'), mg), body_text = mb_render(mk_txt('tpl_' || m.purpose || '_body'), mg)
    where id = m.id;
  end loop;
  for m in select * from mk_messages where status = 'queued' and kind = 'email_out' order by created_at limit 20 for update skip locked loop
    th := null;
    if coalesce(m.meta->>'internal', '') <> 'true' then
      select gmail_thread_id into th from mk_messages
        where inquiry_id = m.inquiry_id and kind = 'email_out' and status = 'sent' and gmail_thread_id is not null
          and coalesce(meta->>'via', '') <> 'gmail_sync' and coalesce(meta->>'internal', '') <> 'true'
        order by created_at desc limit 1;
    end if;
    update mk_messages set status = 'sending', meta = coalesce(meta, '{}') || jsonb_build_object('claimed_at', now()) where id = m.id;
    out := out || jsonb_build_object('id', m.id, 'to', m.to_email, 'subject', m.subject, 'body', m.body_text, 'html', m.body_html, 'thread_id', th);
  end loop;
  return out;
end $$;

create or replace function public.mk_mail_result(p_secret text, p_id uuid, p_ok boolean, p_thread text, p_msgid text, p_error text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform mk_check_secret(p_secret);
  update mk_messages set status = case when p_ok then 'sent' else 'failed' end, sent_at = case when p_ok then now() end,
    gmail_thread_id = coalesce(p_thread, gmail_thread_id), gmail_message_id = coalesce(p_msgid, gmail_message_id), error = left(p_error, 1000)
  where id = p_id;
end $$;

create or replace function public.mk_mail_watch(p_secret text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform mk_check_secret(p_secret);
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'email', lower(i.email),
      'since', to_char(i.created_at at time zone 'America/New_York', 'YYYY/MM/DD'),
      'threads', (select coalesce(jsonb_agg(distinct m.gmail_thread_id), '[]') from mk_messages m where m.inquiry_id = i.id and m.gmail_thread_id is not null
                    and coalesce(m.meta->>'via', '') <> 'gmail_sync' and coalesce(m.meta->>'internal', '') <> 'true'),
      'known', (select coalesce(jsonb_agg(m.gmail_message_id), '[]') from mk_messages m where m.inquiry_id = i.id and m.gmail_message_id is not null)))
    from market_event_inquiries i
    where i.status not in ('spam','lost') and (i.status <> 'completed' or i.event_date > current_date - 45) and i.email is not null), '[]');
end $$;

create or replace function public.mk_mail_inbound(p_secret text, p_inquiry uuid, p_thread text, p_msgid text, p_from text, p_to text, p_subject text, p_body text, p_at timestamptz, p_outgoing boolean) returns boolean
language plpgsql security definer set search_path = public as $$
declare v_created timestamptz;
begin
  perform mk_check_secret(p_secret);
  if exists (select 1 from mk_messages where gmail_message_id = p_msgid) then return false; end if;
  select created_at into v_created from market_event_inquiries where id = p_inquiry;
  if v_created is null then return false; end if;
  if not exists (select 1 from mk_messages where inquiry_id = p_inquiry and gmail_thread_id = p_thread and p_thread is not null)
     and coalesce(p_at, now()) < v_created - interval '2 days' then
    return false;
  end if;
  insert into mk_messages (inquiry_id, kind, status, from_email, to_email, subject, body_text, gmail_thread_id, gmail_message_id, sent_at, created_at, meta)
  values (p_inquiry, case when p_outgoing then 'email_out' else 'email_in' end, case when p_outgoing then 'sent' else 'received' end,
          left(p_from, 300), left(p_to, 300), left(p_subject, 500), left(p_body, 20000), p_thread, p_msgid, p_at, coalesce(p_at, now()),
          jsonb_build_object('via', 'gmail_sync'));
  if not p_outgoing then
    update market_event_inquiries set status = 'contacted', updated_at = now() where id = p_inquiry and status = 'new';
  end if;
  return true;
end $$;

-- ---------- triggers ----------
create or replace function public.mk_inquiry_before() returns trigger
language plpgsql security definer set search_path = public as $$
declare c uuid; tf record; org text;
begin
  if new.service_start is null and new.timeframe is not null then
    select * into tf from mb_parse_timeframe(new.timeframe);
    new.service_start := tf.t_start; new.service_end := tf.t_end;
  end if;
  new.company := nullif(trim(coalesce(new.company, '')), '');
  if new.client_id is null and new.email is not null then
    select id into c from mk_clients where lower(email) = lower(new.email);
    if c is null then
      insert into mk_clients (name, organization, email, phone, client_type)
      values (new.name, new.company, lower(new.email), new.phone,
              case new.event_type when 'Full bar buyout' then 'buyout' when 'Reserved tables' then 'tables' when 'Coffee catering' then 'catering' when 'Class, tasting or pop-up' then 'class' else 'other' end)
      returning id into c;
    end if;
    new.client_id := c;
  end if;
  if new.client_id is not null then
    select organization into org from mk_clients where id = new.client_id;
    if new.company is null and nullif(trim(coalesce(org, '')), '') is not null then new.company := org;
    elsif new.company is not null and nullif(trim(coalesce(org, '')), '') is null then
      update mk_clients set organization = new.company, updated_at = now() where id = new.client_id;
    end if;
  end if;
  if tg_op = 'UPDATE' and new.timeframe is distinct from old.timeframe and new.service_start is not distinct from old.service_start then
    select * into tf from mb_parse_timeframe(new.timeframe);
    new.service_start := coalesce(tf.t_start, new.service_start); new.service_end := coalesce(tf.t_end, new.service_end);
  end if;
  return new;
end $$;

create or replace function public.mk_booked_to_event() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_ev uuid;
begin
  if new.status = 'booked' and new.store_event_id is null and new.event_date is not null then
    insert into store_events (location_id, kind, title, event_date, start_time, end_time, status, expected_guests, contact_name, contact_info, price, notes, created_by, expected_traffic)
    values (mk_location_id(),
            case new.event_type when 'Full bar buyout' then 'buyout' when 'Coffee catering' then 'catering' when 'Reserved tables' then 'room_rental' else 'hosted' end,
            case new.event_type when 'Full bar buyout' then 'Buyout' when 'Reserved tables' then 'Reserved tables' when 'Coffee catering' then 'Coffee catering' else coalesce(nullif(new.event_type_other, ''), 'Event') end
              || ': ' || coalesce(new.company, new.name),
            new.event_date, new.service_start, new.service_end, 'confirmed', mb_guest_count(new.headcount),
            concat_ws(' · ', new.name, new.company), concat_ws(' · ', new.email, new.phone), new.quote_amount,
            concat_ws(E'\n', 'Type: ' || new.event_type, 'When: ' || new.timeframe, 'Guests: ' || new.headcount,
                      'Music/projector: ' || new.entertainment, 'Food: ' || new.food_plans, 'From the request: ' || new.additional_info),
            coalesce(new.handled_by, current_staff_id()),
            case when new.event_type = 'Full bar buyout' then 'busy' else null end)
    returning id into v_ev;
    new.store_event_id := v_ev;
  elsif new.store_event_id is not null and new.quote_amount is distinct from old.quote_amount then
    update store_events set price = new.quote_amount, updated_at = now() where id = new.store_event_id;
  end if;
  if new.store_event_id is not null and tg_op = 'UPDATE' and (new.event_date is distinct from old.event_date or new.service_start is distinct from old.service_start or new.service_end is distinct from old.service_end) then
    update store_events set event_date = new.event_date, start_time = new.service_start, end_time = new.service_end, updated_at = now() where id = new.store_event_id;
  end if;
  if new.store_event_id is not null and tg_op = 'UPDATE' and new.status is distinct from old.status and new.status in ('lost','spam') then
    update store_events set status = 'cancelled', updated_at = now() where id = new.store_event_id;
  elsif new.store_event_id is not null and tg_op = 'UPDATE' and new.status = 'completed' and old.status <> 'completed' then
    update store_events set status = 'done', updated_at = now() where id = new.store_event_id;
  end if;
  return new;
end $$;

create or replace function public.mk_event_checklist() returns trigger
language plpgsql security definer set search_path = public as $$
declare d date := new.event_date; lead uuid := new.event_lead_id; t text := new.event_type;
begin
  if new.store_event_id is not null and (tg_op = 'INSERT' or old.store_event_id is null) then
    if not exists (select 1 from store_event_tasks where event_id = new.store_event_id and template_key like 'mk_%') then
      insert into store_event_tasks (event_id, sort, text, due_on, owner_id, template_key) values
        (new.store_event_id, 10, 'Assign an event lead', current_date, null, 'mk_lead'),
        (new.store_event_id, 20, 'Deposit received', least(d, current_date + mk_num('deposit_due_days', 7)::int), null, 'mk_deposit'),
        (new.store_event_id, 30, 'Schedule staff for the event in Square', greatest(current_date, d - 14), lead, 'mk_staff'),
        (new.store_event_id, 40, 'Confirm details with the client (1-month email)', greatest(current_date, d - 30), null, 'mk_confirm'),
        (new.store_event_id, 60, 'Final guest count received', greatest(current_date, d - 7), null, 'mk_count'),
        (new.store_event_id, 70, 'Balance paid', greatest(current_date, d - mk_num('balance_due_days_before', 7)::int), null, 'mk_balance'),
        (new.store_event_id, 100, 'Close out: notes, anything to bill after the event', d + 1, lead, 'mk_close');
      if t = 'Full bar buyout' then
        insert into store_event_tasks (event_id, sort, text, due_on, owner_id, template_key) values
          (new.store_event_id, 45, 'Post the closure on social and on the door', greatest(current_date, d - 7), lead, 'mk_closure_post'),
          (new.store_event_id, 50, 'Plan drinks and stock for the expected crowd; check the DJ/band and projector plan', greatest(current_date, d - 5), lead, 'mk_buyout_prep'),
          (new.store_event_id, 80, 'Day-of: let the client in an hour early to decorate', d, lead, 'mk_dayof'),
          (new.store_event_id, 90, 'Day-of: track drink sales against the minimum', d, lead, 'mk_minimum');
      elsif t = 'Reserved tables' then
        insert into store_event_tasks (event_id, sort, text, due_on, owner_id, template_key) values
          (new.store_event_id, 80, 'Day-of: put out reserved signs and hold the section', d, lead, 'mk_dayof');
      elsif t = 'Coffee catering' then
        insert into store_event_tasks (event_id, sort, text, due_on, owner_id, template_key) values
          (new.store_event_id, 50, 'Order pastries and supplies (cream, sugar, 8 oz cups' || case when new.wants_tea then ', tea' else '' end || ')', greatest(current_date, d - 3), lead, 'mk_supplies'),
          (new.store_event_id, 80, 'Day-of: set up coffee in the community room', d, lead, 'mk_dayof');
      else
        insert into store_event_tasks (event_id, sort, text, due_on, owner_id, template_key) values
          (new.store_event_id, 80, 'Day-of: set up the space', d, lead, 'mk_dayof');
      end if;
    end if;
  end if;
  return null;
end $$;

create or replace function public.mk_inquiry_after() returns trigger
language plpgsql security definer set search_path = public as $$
declare mg jsonb;
begin
  if tg_op = 'INSERT' then
    if new.status <> 'spam' then perform mk_draft_quote(new.id); end if;
    insert into mk_messages (inquiry_id, kind, status, subject, body_text)
    values (new.id, 'system', 'logged', 'Request received',
            case when new.source = 'web_form' then 'Submitted through the booking form.' else 'Created in the Market Events desk.' end || ' A draft quote was built from the current price list.');
    if new.source = 'web_form' and mk_bool('notify_new_on') and nullif(mk_txt('contact_email'), '') is not null then
      mg := mk_merge(new.id);
      insert into mk_messages (inquiry_id, kind, status, purpose, to_email, from_email, subject, body_text, meta)
      values (new.id, 'email_out', 'queued', 'notify', mk_txt('contact_email'), mk_txt('contact_email'),
              mb_render(mk_txt('tpl_notify_subject'), mg), mb_render(mk_txt('tpl_notify_body'), mg), jsonb_build_object('internal', true));
    end if;
  end if;
  if tg_op = 'UPDATE' and new.event_lead_id is distinct from old.event_lead_id and new.store_event_id is not null and new.event_lead_id is not null then
    update store_events set staff_ids = (select array_agg(distinct x) from unnest(coalesce(staff_ids, '{}') || new.event_lead_id) x), updated_at = now() where id = new.store_event_id;
    update store_event_tasks set owner_id = new.event_lead_id where event_id = new.store_event_id and owner_id is not distinct from old.event_lead_id
      and template_key in ('mk_staff','mk_close','mk_closure_post','mk_buyout_prep','mk_dayof','mk_minimum','mk_supplies') and done_at is null;
  end if;
  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    insert into mk_messages (inquiry_id, kind, status, subject, author_staff_id)
    values (new.id, 'system', 'logged', 'Status: ' || old.status || ' → ' || new.status, current_staff_id());
  end if;
  return null;
end $$;

drop trigger if exists mk_1_inquiry_before on public.market_event_inquiries;
create trigger mk_1_inquiry_before before insert or update on public.market_event_inquiries for each row execute function public.mk_inquiry_before();
drop trigger if exists mk_2_booked_to_event on public.market_event_inquiries;
create trigger mk_2_booked_to_event before update on public.market_event_inquiries for each row execute function public.mk_booked_to_event();
drop trigger if exists mk_inquiry_after on public.market_event_inquiries;
create trigger mk_inquiry_after after insert or update on public.market_event_inquiries for each row execute function public.mk_inquiry_after();
drop trigger if exists mk_event_checklist on public.market_event_inquiries;
create trigger mk_event_checklist after update on public.market_event_inquiries for each row execute function public.mk_event_checklist();

-- ---------- public (anon) ----------
create or replace function public.submit_market_event_inquiry(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_recent int; v_date date; v_type text := nullif(trim(p->>'event_type'), '');
begin
  if coalesce(trim(p->>'website'), '') <> '' then return jsonb_build_object('ok', true); end if;   -- honeypot
  begin v_date := (p->>'event_date')::date; exception when others then v_date := null; end;
  if v_date is null or v_date < current_date or v_date > current_date + 730 then
    raise exception 'Please choose an event date from today forward.' using errcode = '22023';
  end if;
  if v_type is null or v_type not in ('Full bar buyout','Reserved tables','Coffee catering','Class, tasting or pop-up','Other') then
    raise exception 'Please pick what kind of event you are planning.' using errcode = '22023';
  end if;
  if v_type = 'Other' and coalesce(trim(p->>'event_type_other'), '') = '' then
    raise exception 'Please describe your event.' using errcode = '22023';
  end if;
  if coalesce(trim(p->>'name'), '') = '' or coalesce(trim(p->>'email'), '') !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'Please add your name and a valid email.' using errcode = '22023';
  end if;
  select count(*) into v_recent from market_event_inquiries where lower(email) = lower(trim(p->>'email')) and created_at > now() - interval '10 minutes';
  if v_recent >= 3 then raise exception 'We already have your request. We''ll be in touch soon!' using errcode = '22023'; end if;
  insert into market_event_inquiries (name, company, phone, email, event_date, timeframe, event_type, event_type_other, headcount,
    wants_tea, pastries, entertainment, food_plans, heard_about, additional_info, source)
  values (left(trim(p->>'name'), 200), left(nullif(trim(coalesce(p->>'company', '')), ''), 200), left(nullif(trim(coalesce(p->>'phone', '')), ''), 40),
    lower(trim(p->>'email')), v_date, left(nullif(trim(coalesce(p->>'timeframe', '')), ''), 200), v_type,
    case when v_type = 'Other' then left(trim(p->>'event_type_other'), 200) end, left(nullif(trim(coalesce(p->>'headcount', '')), ''), 100),
    coalesce((p->>'wants_tea')::boolean, false) and v_type = 'Coffee catering',
    case when v_type = 'Coffee catering' then nullif(p->>'pastries', '')::int end,
    left(nullif(trim(coalesce(p->>'entertainment', '')), ''), 300), left(nullif(trim(coalesce(p->>'food_plans', '')), ''), 1000),
    left(nullif(trim(coalesce(p->>'heard_about', '')), ''), 500), left(nullif(trim(coalesce(p->>'additional_info', '')), ''), 5000), 'web_form');
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.mk_public_menu() returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'items', (select jsonb_agg(jsonb_build_object('key', key, 'category', category, 'name', name, 'detail', detail, 'unit', unit, 'price', unit_price, 'max_guests', max_guests, 'days', days) order by sort) from mk_items where active),
    'rules', jsonb_build_object('tables', mk_txt('rules_tables'), 'buyout', mk_txt('rules_buyout'), 'catering', mk_txt('rules_catering'), 'food', mk_txt('rules_food')),
    'tables_capacity', mk_num('tables_capacity', 25), 'buyout_hours', mk_txt('buyout_typical_hours'),
    'contact_name', mk_txt('contact_name'), 'contact_email', mk_txt('contact_email'))
$$;

create or replace function public.mk_public_quote(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare q mk_quotes; i market_event_inquiries;
begin
  select * into q from mk_quotes where public_token = p_token;
  if q.id is null or q.status = 'draft' then return null; end if;
  select * into i from market_event_inquiries where id = q.inquiry_id;
  if q.viewed_at is null and q.status = 'sent' then
    update mk_quotes set viewed_at = now() where id = q.id;
    insert into mk_messages (inquiry_id, kind, status, subject) values (i.id, 'system', 'logged', 'Client opened quote v' || q.version);
  end if;
  return jsonb_build_object(
    'status', q.status, 'superseded_by', (select public_token from mk_quotes x where x.inquiry_id = q.inquiry_id and x.status in ('sent','accepted') and x.version > q.version order by version desc limit 1),
    'version', q.version, 'lines', q.lines, 'subtotal', q.subtotal, 'tax', q.tax, 'tax_exempt', q.tax_exempt, 'tax_rate', mk_num('tax_rate', 0.08),
    'gratuity', q.gratuity, 'gratuity_pct', mk_num('gratuity_pct', 0), 'total', q.total, 'deposit', q.deposit, 'balance', q.balance,
    'custom_terms', q.custom_terms, 'sent_at', q.sent_at, 'accepted_at', q.accepted_at, 'accepted_name', q.accepted_name,
    'valid_until', (coalesce(q.sent_at, q.created_at) + make_interval(days => mk_num('quote_valid_days', 14)::int))::date,
    'event', jsonb_build_object('name', i.name, 'company', i.company, 'email', i.email, 'phone', i.phone, 'event_date', i.event_date, 'timeframe', i.timeframe,
       'service_start', i.service_start, 'service_end', i.service_end, 'headcount', i.headcount, 'guests', mb_guest_count(i.headcount),
       'event_type', i.event_type, 'event_type_other', i.event_type_other, 'invoice_url', i.invoice_url),
    'terms', jsonb_build_object('deposit_pct', mk_num('deposit_pct', 0.5), 'deposit_due_days', mk_num('deposit_due_days', 7), 'balance_due_days_before', mk_num('balance_due_days_before', 7),
       'rules_type', case i.event_type when 'Full bar buyout' then mk_txt('rules_buyout') when 'Reserved tables' then mk_txt('rules_tables') when 'Coffee catering' then mk_txt('rules_catering') else '' end,
       'rules_food', mk_txt('rules_food'), 'cancellation', mk_txt('terms_cancellation'),
       'venue_name', mk_txt('venue_name'), 'venue_address', mk_txt('venue_address'),
       'contact_name', mk_txt('contact_name'), 'contact_phone', mk_txt('contact_phone'), 'contact_email', mk_txt('contact_email')));
end $$;

create or replace function public.mk_public_lead(p_token text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare i market_event_inquiries; q mk_quotes;
begin
  select * into i from market_event_inquiries where lead_token = p_token;
  if i.id is null then return null; end if;
  select * into q from mk_quotes where inquiry_id = i.id and status in ('accepted','sent','draft') order by (status = 'accepted') desc, version desc limit 1;
  return jsonb_build_object(
    'event', jsonb_build_object('name', i.name, 'company', i.company, 'phone', i.phone, 'email', i.email, 'event_date', i.event_date, 'timeframe', i.timeframe,
      'service_start', i.service_start, 'service_end', i.service_end, 'headcount', i.headcount,
      'event_type', case when i.event_type = 'Other' then coalesce(nullif(i.event_type_other, ''), 'Other') else i.event_type end,
      'entertainment', i.entertainment, 'food_plans', i.food_plans, 'additional_info', i.additional_info, 'status', i.status, 'internal_notes', i.internal_notes),
    'lead', (select name from staff where id = i.event_lead_id),
    'package', (select jsonb_agg(jsonb_build_object('label', l->>'label', 'detail', l->>'detail', 'qty', l->'qty')) from jsonb_array_elements(q.lines) l where l->>'kind' in ('package','addon','custom')),
    'minimum', (select (l->>'amount')::numeric from jsonb_array_elements(q.lines) l where l->>'item' like 'buyout%' limit 1),
    'tasks', (select jsonb_agg(jsonb_build_object('id', t.id, 'text', t.text, 'due_on', t.due_on, 'done', t.done_at is not null, 'owner', s.name) order by t.sort)
              from store_event_tasks t left join staff s on s.id = t.owner_id where t.event_id = i.store_event_id),
    'contact_name', mk_txt('contact_name'), 'contact_phone', mk_txt('contact_phone'));
end $$;

create or replace function public.mk_lead_task(p_token text, p_task uuid, p_done boolean) returns boolean
language plpgsql security definer set search_path = public as $$
declare i market_event_inquiries;
begin
  select * into i from market_event_inquiries where lead_token = p_token;
  if i.id is null then raise exception 'Link not valid'; end if;
  update store_event_tasks set done_at = case when p_done then now() end, done_by = case when p_done then i.event_lead_id end
   where id = p_task and event_id = i.store_event_id;
  if not found then return false; end if;
  insert into mk_messages (inquiry_id, kind, status, subject)
  select i.id, 'system', 'logged', (case when p_done then 'Checked off: ' else 'Unchecked: ' end) || text || ' (event sheet)' from store_event_tasks where id = p_task;
  return true;
end $$;

create or replace function public.mk_public_survey(p_token text) returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('first_name', split_part(trim(name), ' ', 1), 'event_date', event_date, 'done', survey_at is not null, 'book_again', true)
  from market_event_inquiries where survey_token = p_token
$$;

create or replace function public.mk_submit_survey(p_token text, p_rating integer, p_comments text, p_book_again boolean, p_next_date text default null) returns boolean
language plpgsql security definer set search_path = public as $$
declare i market_event_inquiries;
begin
  select * into i from market_event_inquiries where survey_token = p_token;
  if i.id is null then raise exception 'Link not valid'; end if;
  if i.survey_at is not null then return true; end if;
  if p_rating not between 1 and 5 then raise exception 'Rating must be 1-5'; end if;
  update market_event_inquiries set survey_rating = p_rating, survey_comments = left(p_comments, 4000), survey_book_again = p_book_again, survey_at = now(), updated_at = now() where id = i.id;
  insert into mk_messages (inquiry_id, kind, status, subject, body_text)
  values (i.id, 'system', 'logged', 'Feedback: ' || repeat('★', p_rating) || case when p_book_again then ' · wants to book again' else '' end,
          concat_ws(E'\n', nullif(left(p_comments, 4000), ''), case when p_book_again and nullif(p_next_date, '') is not null then 'Next date in mind: ' || left(p_next_date, 100) end));
  return true;
end $$;

-- ---------- desk: create an event by hand ----------
create or replace function public.mk_create_event(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid; v_type text := nullif(trim(p->>'event_type'), ''); v_status text := coalesce(nullif(p->>'status', ''), 'new');
        v_start time := nullif(p->>'start_time', '')::time; v_end time := nullif(p->>'end_time', '')::time; v_tf text; v_std boolean;
begin
  if not mk_can_edit() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if nullif(p->>'event_date', '') is null then raise exception 'Pick an event date.'; end if;
  if nullif(trim(coalesce(p->>'name', '')), '') is null and nullif(trim(coalesce(p->>'company', '')), '') is null then raise exception 'Add a point of contact or a company.'; end if;
  if v_status not in ('new','contacted','quoted','booked') then v_status := 'new'; end if;
  v_std := v_type in ('Full bar buyout','Reserved tables','Coffee catering','Class, tasting or pop-up');
  v_tf := nullif(concat_ws('–', to_char(v_start, 'FMHH12:MIam'), to_char(v_end, 'FMHH12:MIam')), '');
  insert into market_event_inquiries (name, company, email, phone, event_date, timeframe, service_start, service_end, event_type, event_type_other, headcount,
    wants_tea, pastries, entertainment, food_plans, heard_about, additional_info, source, handled_by, status)
  values (coalesce(nullif(trim(p->>'name'), ''), trim(p->>'company')), nullif(trim(p->>'company'), ''), lower(nullif(trim(p->>'email'), '')), nullif(trim(p->>'phone'), ''),
          (p->>'event_date')::date, coalesce(v_tf, nullif(trim(p->>'timeframe'), '')), v_start, v_end,
          case when v_std then v_type else 'Other' end, case when v_std then null else coalesce(v_type, 'Event') end, nullif(trim(p->>'headcount'), ''),
          coalesce((p->>'wants_tea')::boolean, false), nullif(p->>'pastries', '')::int, nullif(trim(p->>'entertainment'), ''), nullif(trim(p->>'food_plans'), ''),
          nullif(trim(p->>'heard_about'), ''), nullif(trim(p->>'notes'), ''), 'desk', current_staff_id(), 'new')
  returning id into v;
  if v_status <> 'new' then update market_event_inquiries set status = v_status, updated_at = now() where id = v; end if;
  return v;
end $$;

-- ---------- RLS ----------
drop policy if exists mk_inq_edit_select on public.market_event_inquiries;
create policy mk_inq_edit_select on public.market_event_inquiries for select to authenticated using (mk_can_edit() or (event_lead_id is not null and event_lead_id = current_staff_id()));
drop policy if exists mk_inq_edit_update on public.market_event_inquiries;
create policy mk_inq_edit_update on public.market_event_inquiries for update to authenticated using (mk_can_edit()) with check (mk_can_edit());
drop policy if exists mk_inq_edit_insert on public.market_event_inquiries;
create policy mk_inq_edit_insert on public.market_event_inquiries for insert to authenticated with check (mk_can_edit());
do $$ declare t text; begin
  foreach t in array array['mk_clients','mk_settings','mk_items','mk_quotes','mk_messages'] loop
    execute format('drop policy if exists %I on public.%I', t || '_edit_all', t);
    execute format('create policy %I on public.%I for all to authenticated using (public.mk_can_edit()) with check (public.mk_can_edit())', t || '_edit_all', t);
  end loop;
end $$;

-- ---------- grants ----------
do $$ declare r record; begin
  for r in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and (p.proname like 'mk\_%' or p.proname = 'submit_market_event_inquiry') loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
    if r.proname in ('submit_market_event_inquiry','mk_public_menu','mk_public_quote','mk_public_lead','mk_lead_task','mk_public_survey','mk_submit_survey',
                     'mk_mail_outbox','mk_mail_result','mk_mail_watch','mk_mail_inbound') then
      execute format('grant execute on function %s to anon, authenticated', r.sig);
    elsif r.proname in ('mk_can_edit','mk_location_id','mk_draft_quote','mk_new_version','mk_save_quote','mk_queue_email','mk_create_event','mk_quote_totals','mk_merge','mk_schedule_followups') then
      execute format('grant execute on function %s to authenticated', r.sig);
    end if;
    execute format('grant execute on function %s to service_role', r.sig);
  end loop;
end $$;
