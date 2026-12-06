-- Booking is no longer closed overnight (midnight to 4 AM): the family doesn't mind
-- getting booking emails at any hour. The 'blackout' setting is removed and
-- private.in_blackout() now always answers false, so require_open_hours() (called by
-- the booking, sign-up and change functions) never blocks anything and the calendars
-- report blackout = false without those functions needing to be redefined.

delete from public.settings where key = 'blackout';

create or replace function private.in_blackout(at_time timestamptz default now()) returns boolean
language sql stable as $$ select false $$;
