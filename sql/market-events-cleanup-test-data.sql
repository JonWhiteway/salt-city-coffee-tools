-- Removes the four test requests used to check the Market events system (names start with ZZTEST).
-- Run once in the Supabase SQL editor (Inventory Tracker project) BEFORE installing the Gmail script,
-- otherwise their queued "new request" alerts would be emailed to Jacob.
delete from store_event_tasks where event_id in (select store_event_id from market_event_inquiries where name like 'ZZTEST%' and store_event_id is not null);
delete from market_event_inquiries where name like 'ZZTEST%';   -- quotes and messages go with them
delete from store_events where title like '%ZZTEST%';
delete from mk_clients where email like 'zztest%@example.com';
select (select count(*) from market_event_inquiries) as requests_left, (select count(*) from mk_messages) as messages_left;
