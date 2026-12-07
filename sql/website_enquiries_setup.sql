-- website_enquiries_setup.sql
-- Receiving table for the public website forms: Contact, Ask NucCol, Work With Us.
--
-- Replaces FormSubmit. Until now those three forms posted to formsubmit.co, a
-- free third-party service that received every enquirer's name, email, company
-- and message before forwarding it on, and appended its own adverts to the mail
-- it sent us. Posting here instead keeps enquiries inside infrastructure we
-- already hold an account and a data processing agreement for.
--
-- Nothing existing is touched: this creates one new table in public, enables
-- RLS on it, and grants only what the forms need. Written to the same pattern
-- as sor_enquiries_setup.sql.
--
-- GRANTS ARE EXPLICIT AND DELIBERATE, for the same reason given in that file:
-- since 30 October 2026 a table created without grants returns "permission
-- denied" to PostgREST on existing projects.
--
-- THE IMPORTANT LINE: anon gets INSERT and nothing else. The forms can write an
-- enquiry; the public key cannot read one back. These rows carry a named
-- contact and their email, so anon must never hold SELECT on this table.
--
-- Safe to run more than once.

create extension if not exists pgcrypto;

create table if not exists public.website_enquiries (
  id                uuid primary key default gen_random_uuid(),
  created_at        timestamptz not null default now(),

  -- which form, and where it was submitted from
  form              text not null,
  form_version      text,
  source_url        text,

  -- who
  contact_name      text not null,
  contact_email     text not null,
  company           text,
  phone             text,

  -- what they said
  subject           text,
  message           text,
  publish_consent   boolean,

  -- the submission exactly as sent, so nothing is lost if a form gains fields
  payload           jsonb not null,

  -- handling
  status            text not null default 'new',
  assigned_to       text,
  notes             text,

  constraint website_enquiries_form_known
    check (form in ('contact', 'ask-nuccol', 'work-with-us'))
);

comment on table public.website_enquiries is
  'Submissions from the public website forms (contact, ask-nuccol, work-with-us). anon holds INSERT only — never grant anon SELECT, these rows carry named contacts.';
comment on column public.website_enquiries.form is
  'Which form produced the row. Decides which mailbox the notification trigger sends to.';
comment on column public.website_enquiries.payload is
  'The whole submission as received. Structured columns above are for querying; this is the record of what was actually sent.';
comment on column public.website_enquiries.publish_consent is
  'Ask NucCol only: whether the enquirer agreed their question may be published.';
comment on column public.website_enquiries.status is
  'new | acknowledged | answered | closed | spam';

create index if not exists website_enquiries_created_idx on public.website_enquiries (created_at desc);
create index if not exists website_enquiries_status_idx  on public.website_enquiries (status);
create index if not exists website_enquiries_form_idx    on public.website_enquiries (form);
create index if not exists website_enquiries_email_idx   on public.website_enquiries (lower(contact_email));

-- ── row level security ───────────────────────────────────────────────────────
alter table public.website_enquiries enable row level security;

-- Anonymous submission, with the shape of a legitimate enquiry enforced in the
-- policy rather than trusted from the client. Keeps the obvious junk out and
-- caps how much a single request can write.
drop policy if exists website_enquiries_anon_insert on public.website_enquiries;
create policy website_enquiries_anon_insert
  on public.website_enquiries
  for insert
  to anon
  with check (
    form in ('contact', 'ask-nuccol', 'work-with-us')
    and char_length(contact_name)  between 1 and 120
    and char_length(contact_email) <= 200
    and contact_email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
    and coalesce(char_length(company), 0) <= 200
    and coalesce(char_length(phone),   0) <= 40
    and coalesce(char_length(subject), 0) <= 300
    and coalesce(char_length(message), 0) <= 8000
    and coalesce(char_length(source_url), 0) <= 500
    and pg_column_size(payload) <= 16384
    and status = 'new'
    and assigned_to is null
    and notes is null
  );

-- Signed-in NucCol staff read and work the enquiries.
drop policy if exists website_enquiries_auth_all on public.website_enquiries;
create policy website_enquiries_auth_all
  on public.website_enquiries
  for all
  to authenticated
  using (true)
  with check (true);

-- ── grants (required since 30 October 2026) ──────────────────────────────────
grant usage on schema public to anon, authenticated, service_role;

grant insert
  on public.website_enquiries
  to anon;

grant select, insert, update, delete
  on public.website_enquiries
  to authenticated;

grant select, insert, update, delete
  on public.website_enquiries
  to service_role;

notify pgrst, 'reload schema';

-- ── checks ───────────────────────────────────────────────────────────────────

-- 1. grants are as intended: anon INSERT only, no anon SELECT.
select grantee, string_agg(privilege_type, ', ' order by privilege_type) as privileges
from information_schema.role_table_grants
where table_schema = 'public'
  and table_name = 'website_enquiries'
  and grantee in ('anon', 'authenticated', 'service_role')
group by grantee
order by grantee;

-- 2. RLS on, two policies present.
select relname, relrowsecurity as rls_enabled,
       (select count(*) from pg_policies
         where schemaname = 'public' and tablename = 'website_enquiries') as policies
from pg_class
where oid = 'public.website_enquiries'::regclass;

-- 3. Nothing in it yet.
select count(*) as enquiries from public.website_enquiries;

-- ── afterwards ───────────────────────────────────────────────────────────────
-- 1. Confirm the table is switched on in Dashboard → Settings → API → Data API,
--    under exposed schemas/tables.
-- 2. Run website_enquiries_notify.sql so submissions actually reach a mailbox.
-- 3. Only then deploy the updated contact.html, ask-nuccol.html and
--    work-with-us.html. Deploying the pages before the table exists means the
--    forms will show their "could not send" fallback instead of succeeding.
