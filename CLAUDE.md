# CLAUDE.md: Ziso Ceramics systems

Read this before working in this repository. The repository is **public**: never commit secrets, tokens, customer data, staff pay, bank data or private details.

## What this repo is
- `src/`, `docs/`: the zisoceramics.com website (static build; `docs/` is what gets published). It also includes the shop (`docs/shop`), the customer order page (`docs/my`), the pay pages (`docs/pay`) and the staff CRM (`docs/crm`).
- `crm-ai/`: SQL (Supabase, project "ziso-whatsapp") and the source of the CRM edge functions (chat `ask`, cheques, goods-in, staff connector, warehouse screen and more). Deployed functions are thin loaders pinned to a commit sha of this repo. After a merge, re-pin to the new sha.
- `bot/`, `whatsapp/`: the customer chat bot (site + WhatsApp) and its knowledge.
- `supplier-portal/`, `supplier-voice/`: supplier price-list intake and transcription of supplier voice notes.
- `supabase/`: functions and migrations.

## Business rules that code must enforce
- **Iron rule:** no goods leave without an invoice, and goods out must match exactly what the customer bought (same SKU, same quantity). A mismatch is fixed in the order and invoice before the goods leave.
- **Every order is complete:** party + a real SKU (from the item card or supplier price list, never free text) + quantity + price. An incomplete draft cannot be confirmed and stays in its owner's daily chase.
- **SKUs are never shown on customer-facing documents** (quotes, invoices, receipts, PDFs, the customer page). Staff can see them.
- **Loops close by themselves:** payment → receipt, refund → credit note, PO → supplier OK → goods → supplier invoice, deal → invoice/delivery. Checked at least hourly. Alert only when stuck.
- **One customer file** in both the CRM and the books, created together. A new customer needs a phone number.
- **Money and outward sends** (customer, supplier, bank) always need a human press. No bulk deletes, cancels or mass sends from any chat or connector.
- **Only the owner (Aviv) changes rules, settings, prompts, price rules, permissions or code.** Staff tools are a closed list of business actions, enforced on the server, with refusals logged.
- **Staff UI:** staff are not technical. Use the fewest buttons, one obvious next step, tappable choices prefilled with the best guess, minimal typing, light motion (`crm/nav.js`, honour reduced motion), and mobile first. Hebrew, RTL.
- **Law (Israel):** privacy and data-security regulations (minimal customer data, ID numbers only in the customer file), accessibility IS 5568 on the site, consumer protection, spam law section 30A (marketing only with consent), labour law (staff reminders only Sun-Thu 08:00-18:00 and Fri 08:00-13:30, never on Saturday).
- **Migrations:** additive only. Avoid DROP and DELETE in migrations, and test in a rolled-back run first.

## Plan and timeline (as of 20.12.2026)
- **January 2027 is a parallel month:** Priority stays the only legal system. SUMIT and our data run in shadow as drafts only. Never issue two legal documents for one deal.
- **1.2.2027:** cutover. SUMIT issues the legal income documents. The accountant's office keeps the double-entry books, and we send them everything. We keep backups and the data.
- **Stock:** the CRM is the internal working stock book. The official stock movement book is SUMIT's stock module for items costing ₪350 or more per unit, fed once a day from a queue (`crm_stock_book_feed`: goods-in and corrections batched daily; invoices reduce stock in real time). The opening balance comes from the 31.12.2026 count. Never use SUMIT "איפוס מלאי".
- **Staff Claude project (from 1.1.2027):** each staff member uses their own Claude (Team plan) with the "Ziso CRM" remote MCP connector (`crm-mcp`). Supported: end-to-end orders, PO capture ("הזמנתי", including spoken "I closed with supplier X"), shared visibility of all orders, a "what happened today" feed, a closed-deal one-liner to everyone, task handoffs between staff, and media sharing with a consent flag. The warehouse uses one big-button phone screen (`crm/snap.html`) that opens tiles one at a time.
- **North star:** move the business to a positive cash balance during 2027. Prefer work that raises receipts, protects margin, or closes loops. Flag anything that costs money without a clear cash return.
