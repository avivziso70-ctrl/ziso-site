-- applied 9.12.2026 as migration crm_deals_quote_at
alter table public.crm_deals add column if not exists quote_at timestamptz, add column if not exists quote_by text;
create index if not exists crm_deals_quote_at_idx on public.crm_deals (quote_at desc) where quote_at is not null;
comment on column public.crm_deals.quote_at is 'When the quote page of this order was last sent to the customer on WhatsApp (order.html, 9.12.2026); lists it under הצעות מחיר in documents.html';
