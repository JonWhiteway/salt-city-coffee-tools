-- Market events: booking request -> quote -> accept -> Square invoice -> event checklist
-- Mirrors the Mobile Bar system (mb_*), kept in its own tables so the two never interfere.

create table if not exists public.mk_clients (
  id uuid primary key default gen_random_uuid(),
  name text, organization text, email text, phone text, client_type text,
  tax_exempt boolean not null default false, notes text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create unique index if not exists mk_clients_email_uq on public.mk_clients (lower(email)) where email is not null;

create table if not exists public.market_event_inquiries (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  name text not null check (char_length(name) between 1 and 200),
  company text check (company is null or char_length(company) <= 200),
  phone text check (phone is null or char_length(phone) between 7 and 40),
  email text check (email is null or (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' and char_length(email) <= 254)),
  event_date date not null,
  timeframe text check (timeframe is null or char_length(timeframe) <= 200),
  service_start time, service_end time,
  event_type text not null check (event_type in ('Full bar buyout','Reserved tables','Coffee catering','Class, tasting or pop-up','Other')),
  event_type_other text check (event_type_other is null or char_length(event_type_other) <= 200),
  headcount text check (headcount is null or char_length(headcount) <= 100),
  wants_tea boolean not null default false,
  pastries integer check (pastries is null or pastries between 0 and 1000),
  entertainment text check (entertainment is null or char_length(entertainment) <= 300),
  food_plans text check (food_plans is null or char_length(food_plans) <= 1000),
  heard_about text check (heard_about is null or char_length(heard_about) <= 500),
  additional_info text check (additional_info is null or char_length(additional_info) <= 5000),
  status text not null default 'new' check (status in ('new','contacted','quoted','booked','completed','lost','spam')),
  internal_notes text, quote_amount numeric,
  source text not null default 'web_form',
  handled_by uuid references public.staff(id),
  client_id uuid references public.mk_clients(id),
  store_event_id uuid references public.store_events(id),
  event_lead_id uuid references public.staff(id),
  lead_token text unique default encode(gen_random_bytes(18), 'hex'),
  survey_token text unique default encode(gen_random_bytes(18), 'hex'),
  square_customer_id text, square_order_id text, square_invoice_id text, square_invoice_number text,
  invoice_status text, invoice_url text,
  deposit_paid_at timestamptz, balance_paid_at timestamptz, accepted_at timestamptz, completed_at timestamptz,
  survey_rating integer, survey_comments text, survey_book_again boolean, survey_at timestamptz
);
create index if not exists market_event_inquiries_status_idx on public.market_event_inquiries (status, event_date);
create index if not exists market_event_inquiries_created_idx on public.market_event_inquiries (created_at desc);
comment on table public.market_event_inquiries is 'Event requests for the Salt City Coffee bar at the Market (buyouts, reserved tables, community-room coffee catering, classes). Inserted from the public form ONLY via submit_market_event_inquiry() (anon RPC, validated, rate-limited). Worked in market-events-desk by the Market manager and COO/CEO/CBO. Set updated_at explicitly on update.';

create table if not exists public.mk_settings (
  key text primary key, value jsonb, label text, help text, sort integer not null default 100,
  updated_at timestamptz not null default now(), updated_by uuid references public.staff(id)
);
comment on table public.mk_settings is 'Market events rules, terms text and email templates, edited from the Market Events desk. value is jsonb (number, text or bool).';

create table if not exists public.mk_items (
  id uuid primary key default gen_random_uuid(),
  key text unique,
  category text not null default 'add-on' check (category in ('coffee','tea','pastries','tables','buyout','add-on','other')),
  name text not null, detail text, unit text not null default 'each',
  unit_price numeric, min_guests integer, max_guests integer, days text,
  taxable boolean not null default true, active boolean not null default true, sort integer not null default 100,
  updated_at timestamptz not null default now()
);
comment on table public.mk_items is 'Market events price list. coffee rows are sized by max_guests; tables/buyout rows by days (sun-thu / fri-sat). Edited in the desk Pricing tab; the public form reads it through mk_public_menu().';

create table if not exists public.mk_quotes (
  id uuid primary key default gen_random_uuid(),
  inquiry_id uuid not null references public.market_event_inquiries(id) on delete cascade,
  version integer not null default 1,
  status text not null default 'draft' check (status in ('draft','sent','accepted','declined','superseded')),
  lines jsonb not null default '[]', tax_exempt boolean not null default false,
  subtotal numeric, taxable_subtotal numeric, tax numeric, gratuity_base numeric, gratuity numeric,
  total numeric, deposit numeric, balance numeric,
  rules jsonb, flags jsonb not null default '[]', custom_terms text,
  public_token text unique default encode(gen_random_bytes(18), 'hex'),
  sent_at timestamptz, viewed_at timestamptz, accepted_at timestamptz, accepted_name text, accepted_meta jsonb,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  updated_by uuid references public.staff(id)
);
create index if not exists mk_quotes_inquiry_idx on public.mk_quotes (inquiry_id, version desc);

create table if not exists public.mk_messages (
  id uuid primary key default gen_random_uuid(),
  inquiry_id uuid not null references public.market_event_inquiries(id) on delete cascade,
  kind text not null check (kind in ('email_out','email_in','note','call','system')),
  status text not null default 'logged' check (status in ('logged','draft','scheduled','queued','sending','sent','failed','received','canceled')),
  purpose text, to_email text, from_email text, subject text, body_text text, body_html text,
  send_after timestamptz, author_staff_id uuid references public.staff(id),
  gmail_thread_id text, gmail_message_id text unique, sent_at timestamptz, error text, meta jsonb,
  created_at timestamptz not null default now()
);
create index if not exists mk_messages_inquiry_idx on public.mk_messages (inquiry_id, created_at);
create index if not exists mk_messages_outbox_idx on public.mk_messages (status, send_after) where status in ('scheduled','queued');

alter table public.mk_clients enable row level security;
alter table public.market_event_inquiries enable row level security;
alter table public.mk_settings enable row level security;
alter table public.mk_items enable row level security;
alter table public.mk_quotes enable row level security;
alter table public.mk_messages enable row level security;

insert into public.internal_job_secrets (name, secret)
select 'market_events', encode(gen_random_bytes(24), 'hex')
where not exists (select 1 from public.internal_job_secrets where name = 'market_events');
