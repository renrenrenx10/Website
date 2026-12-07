-- website_enquiries_notify.sql
-- Emails us whenever a public form submission lands, so enquiries do not sit
-- unread in a table.
--
-- WHY THIS EXISTS. FormSubmit's one real virtue was that it emailed us. Moving
-- the forms to Supabase removes that, so it has to be replaced or enquiries are
-- silently lost. It also fixes an existing gap: sor_enquiries (the Nuclear
-- Opportunity Enquiry form) has never notified anyone — those rows have only
-- ever been visible to someone who went looking in the table.
--
-- WHY SQL AND NOT AN EDGE FUNCTION. This runs entirely in the database using
-- pg_net, so there is nothing to deploy and no Supabase CLI needed. Paste it
-- into the SQL editor and it is live.
--
-- FAILURE BEHAVIOUR. The enquiry row is committed first; the email is sent
-- after, fire-and-forget. If Resend is down we still hold the enquiry — which
-- is strictly better than FormSubmit, where an outage meant the enquiry was
-- gone. Check 3 at the bottom shows any failed sends.
--
-- Safe to run more than once.

create extension if not exists pg_net;   -- creates and owns the `net` schema

-- ── 1. store the Resend API key ──────────────────────────────────────────────
-- Paste your key between the quotes below and run. It must be a Resend API
-- KEY, which begins with  re_  and is created at resend.com → API Keys
-- (Sending access is enough). It is shown once, so copy it then.
--
-- NOT the DKIM record from your DNS. The `resend._domainkey` TXT value that
-- starts  p=MIGfMA0GCS...  is a public key other mail servers use to verify
-- your signatures. It is not a credential and will not authenticate anything.
--
-- This block is idempotent: run it again with a new key to rotate it.

do $$
declare
  -- ▼▼▼ REPLACE THIS ONE LINE WITH YOUR RESEND API KEY ▼▼▼
  v_key text := 'PASTE_YOUR_RESEND_API_KEY_HERE';
  -- ▲▲▲ nothing else in this block needs editing ▲▲▲
begin
  if v_key like 'p=%' or length(v_key) > 200 then
    raise exception
      'That looks like a DKIM public key from DNS, not a Resend API key. '
      'You want the value from resend.com -> API Keys, which starts with re_';
  end if;

  if v_key not like 're\_%' then
    raise exception
      'v_key is not a Resend API key — it must start with re_. '
      'If the placeholder is still there, replace that one line and run again.';
  end if;

  if exists (select 1 from vault.secrets where name = 'resend_api_key') then
    perform vault.update_secret(
      (select id from vault.secrets where name = 'resend_api_key'), v_key);
    raise notice 'resend_api_key rotated.';
  else
    perform vault.create_secret(
      v_key, 'resend_api_key', 'Resend key for enquiry notifications');
    raise notice 'resend_api_key stored.';
  end if;
end $$;

-- The key lives in Supabase Vault, encrypted. It is never exposed to the
-- browser, unlike the anon key.

-- ── 2. who gets told ─────────────────────────────────────────────────────────
-- Edit these two lines if routing changes.
create or replace function public.enquiry_recipient(p_form text)
returns text
language sql
immutable
as $$
  select case p_form
           when 'opportunity' then 'fit4@nuccol.co.uk'
           else                    'enquiries@nuccol.co.uk'
         end;
$$;

comment on function public.enquiry_recipient(text) is
  'Maps a form name to the mailbox that should be notified. Edit here, not in the trigger.';

-- ── 3. the notifier ──────────────────────────────────────────────────────────
create or replace function public.notify_enquiry()
returns trigger
language plpgsql
security definer
set search_path = public, net, vault, extensions
as $$
declare
  v_key       text;
  v_form      text;
  v_name      text;
  v_email     text;
  v_company   text;
  v_to        text;
  v_body      text;
  v_fields    text;
  v_payload   jsonb;
begin
  select decrypted_secret into v_key
  from vault.decrypted_secrets
  where name = 'resend_api_key';

  if v_key is null then
    raise warning 'notify_enquiry: no resend_api_key in vault; enquiry % saved but not emailed', new.id;
    return new;
  end if;

  -- Both tables are supported; read whichever columns this one has.
  if tg_table_name = 'website_enquiries' then
    v_form    := new.form;
    v_name    := new.contact_name;
    v_email   := new.contact_email;
    v_company := new.company;
    v_payload := new.payload;
  else
    v_form    := 'opportunity';
    v_name    := new.contact_name;
    v_email   := new.contact_email;
    v_company := new.company;
    v_payload := new.payload;
  end if;

  v_to := public.enquiry_recipient(v_form);

  -- Flatten the submission into readable lines, longest-lived approach: it
  -- survives a form gaining fields without this function being touched.
  select string_agg(format('%s: %s', key, value), E'\n' order by key)
  into v_fields
  from jsonb_each_text(coalesce(v_payload, '{}'::jsonb))
  where value is not null and value <> '';

  v_body := format(
    E'A new enquiry has arrived from the %s form.\n\n'           ||
    E'Name:    %s\n'                                             ||
    E'Email:   %s\n'                                             ||
    E'Company: %s\n\n'                                           ||
    E'------------------------------------------------------------\n' ||
    E'All submitted fields:\n\n%s\n\n'                          ||
    E'------------------------------------------------------------\n' ||
    E'Reply directly to this email to answer %s.\n'               ||
    E'Reference: %s\n'                                            ||
    E'Received:  %s',
    v_form,
    coalesce(v_name,    '(not given)'),
    coalesce(v_email,   '(not given)'),
    coalesce(v_company, '(not given)'),
    coalesce(v_fields,  '(none)'),
    coalesce(v_name, 'the enquirer'),
    new.id,
    to_char(new.created_at at time zone 'Europe/London', 'DD Mon YYYY HH24:MI')
  );

  perform net.http_post(
    url     := 'https://api.resend.com/emails',
    headers := jsonb_build_object(
                 'Authorization', 'Bearer ' || v_key,
                 'Content-Type',  'application/json'),
    body    := jsonb_build_object(
                 'from',     'NucCol Website <noreply@nuccol.co.uk>',
                 'to',       jsonb_build_array(v_to),
                 'reply_to', v_email,
                 'subject',  format('New %s enquiry — %s%s',
                                    v_form,
                                    coalesce(v_name, 'website visitor'),
                                    case when v_company is null or v_company = ''
                                         then '' else ' (' || v_company || ')' end),
                 'text',     v_body)
  );

  return new;
exception
  when others then
    -- Never let a notification failure roll back the enquiry itself.
    raise warning 'notify_enquiry: enquiry % saved but notification failed: %', new.id, sqlerrm;
    return new;
end;
$$;

comment on function public.notify_enquiry() is
  'After-insert notifier for the public enquiry tables. Reads the Resend key from Vault and posts via pg_net. Swallows its own errors so a failed send can never lose an enquiry.';

-- ── 4. attach it ─────────────────────────────────────────────────────────────
drop trigger if exists website_enquiries_notify on public.website_enquiries;
create trigger website_enquiries_notify
  after insert on public.website_enquiries
  for each row execute function public.notify_enquiry();

-- Also covers the Nuclear Opportunity Enquiry form, which has never notified
-- anyone. Comment this block out if you would rather leave it as it was.
drop trigger if exists sor_enquiries_notify on public.sor_enquiries;
create trigger sor_enquiries_notify
  after insert on public.sor_enquiries
  for each row execute function public.notify_enquiry();

-- ── checks ───────────────────────────────────────────────────────────────────

-- 1. the key is in the vault (shows the name only, never the secret).
select name, created_at from vault.secrets where name = 'resend_api_key';

-- 2. both triggers are attached.
select event_object_table as table_name, trigger_name, action_timing, event_manipulation
from information_schema.triggers
where trigger_name in ('website_enquiries_notify', 'sor_enquiries_notify')
order by table_name;

-- 3. recent send attempts. Run this after your test submission.
--    status_code 200 means Resend accepted it. Anything else is the reason why not.
select id, status_code, left(content, 300) as response, created
from net._http_response
order by created desc
limit 5;

-- ── test ─────────────────────────────────────────────────────────────────────
-- Submit the live contact form once, then run check 3. If status_code is 200
-- and no mail arrives, the From address is the usual cause: 'noreply@nuccol.co.uk'
-- must sit on a domain verified in Resend. Change it in notify_enquiry() above.
