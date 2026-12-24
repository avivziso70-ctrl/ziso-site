# Cloud functions copied from Supabase (1.12.2026)

These 30 functions were running in the Supabase project `ziso-whatsapp` with no copy of their code anywhere else.
The code here is exactly what was deployed on 1.12.2026. If a function is ever lost or broken, deploy it again from
its folder (same name, same "verify JWT" setting as in the table). When you change one of them, change the file here
first and deploy from it, so this folder never falls behind.

Do not deploy `wa-webhook` from here before pull request 326 is merged: the live version (37) answers WhatsApp with one
fixed line only, and this copy is older and would turn the AI answers back on.

`sumit-docs` has tests next to it (mocked SUMIT, dummy data): `node --test --experimental-strip-types supabase/functions/sumit-docs/index.test.mjs`.

No secrets are stored in these files: keys and tokens live in Supabase secrets or in database tables.

| function | version copied | verify JWT |
|---|---|---|
| backup-export | 1 | no |
| calls-ingest | 18 | no |
| crm-admin | 11 | no |
| crm-import | 15 | no |
| crm-media | 11 | no |
| crm-summary | 13 (22.12.2026) | no |
| fin-card-live | 9 | no |
| fin-card-tx | 4 | yes |
| img-peek | 9 | no |
| lead-intake | 14 | no |
| marketing-media | 9 | no |
| payment-proof | 11 (22.12.2026) | no |
| priority-robot-upload | 9 | no |
| social-onboard | 15 | no |
| social-sign | 8 | no |
| social-webhook | 21 | no |
| sumit-docs | 13 (24.12.2026) | yes |
| sumit-sync | 8 | yes |
| tranzila-ping | 13 | yes |
| wa-bootstrap | 18 | no |
| wa-doc-deliver | 10 | no |
| wa-export | 17 | no |
| wa-family-brief | 14 | no |
| wa-media-peek | 12 (22.12.2026) | no |
| wa-onboard | 16 | no |
| wa-send | 11 | no |
| wa-staff | 12 | no |
| wa-staff-voice | 8 | no |
| wa-template-submit | 9 | no |
| wa-webhook | 35 | no |

## Where the other functions live

- `crm-ai/` : crm-ai-triage (`index.ts`), crm-ai-reply (`reply/`), crm-ask (`ask/`), crm-push (`push/`), crm-pay, crm-pay-notify,
  crm-po, crm-receive, crm-refund, crm-cheque, crm-my-doc, crm-my-invite, crm-my-pics, wa-template-mypage, books-reader
- `supplier-portal/` : supplier-upload, supplier-parse, supplier-images, supplier-archive, supplier-wa, supplier-wake, supplier-photo-in
- `supplier-voice/`, `shop/function/` (shop), `bot/functions/ziso-bot/`, `whatsapp/late-bot/` (wa-late-bot)

## Not copied on purpose

`wa-doc-ofir-refund-once`, `wa-doc-template-once` and `staff-contacts-once` are finished one-time jobs whose code holds
personal details of customers or staff. This repository is public, so they stay out. They should be deleted in the
Supabase dashboard.
