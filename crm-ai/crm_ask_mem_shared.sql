-- Shared memory of the business (Aviv 21.12.2026: "אנחנו רוצים להחליף את כל העבודה הידנית בעסק, את כל הקלסטרים, הערה ידנית,
-- הפרויקט הוא משותף, הזיכרון הוא משותף, והוא מתמשך"; "תלמד תוך כדי עם איזה נהגים אנחנו עובדים"). A note in crm_ask_mem can be
-- shared: then every staff member's Claude reads it with every question. Facts about how the business works only (a driver
-- we use, a supplier's real lead time, what was agreed with a supplier). Never rules: the chat treats these lines as
-- information, and only the owner changes rules. Never personal details of customers or staff (a customer's matter goes in
-- that customer's file). The writer still sees and deletes their own notes in "מה קלוד זוכר עליי". No DROP.
alter table public.crm_ask_mem add column if not exists shared boolean not null default false;
create index if not exists crm_ask_mem_shared on public.crm_ask_mem (created_at desc) where shared;
