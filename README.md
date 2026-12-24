# Shopify Order Fraud & VIP Ops (n8n + HMAC + Supabase + Gemini + Slack)

n8n workflow for handling Shopify `orders/create` webhooks: verifies the **cryptographic `X-Shopify-Hmac-Sha256` signature** over raw request bytes, responds to Shopify within its 5-second webhook SLA, logs orders and line items **idempotently** into **PostgreSQL / Supabase**, scores fraud risk vs VIP status deterministically, drafts fulfillment guidance and customer emails with **Google Gemini** only for flagged orders, and posts Block Kit cards to Slack.

<!-- Add screenshots of the imported workflow canvas, Slack FRAUD HOLD / VIP cards, and Supabase table here (e.g. ./images/canvas.png) -->

## Architecture

```mermaid
flowchart LR
    subgraph S1["1. Webhook & HMAC Security"]
        W["Webhook POST<br/>/shopify-order-created<br/>(rawBody: true)"] --> CR["Crypto Node:<br/>HMAC-SHA256 (base64)"]
        CR --> VS["Verify Signature &<br/>Score Risk / VIP"]
        VS --> IFH{"Valid<br/>HMAC?"}
        IFH -- "No" --> R401["Respond 401<br/>Invalid HMAC"]
        IFH -- "Yes" --> R200["Respond 200 OK<br/>(meets 5s SLA)"]
    end

    subgraph S2["2. Idempotent Supabase Sync"]
        R200 --> PG["Postgres CTE:<br/>orders + items"]
        PG --> MRG["Merge DB &<br/>Dedup State"]
        MRG --> IFN{"New VIP or<br/>Fraud Hold?"}
        IFN -- "No (Standard / Dup)" --> DONE["Done silently"]
    end

    subgraph S3["3. AI Ops Brief (Gemini)"]
        IFN -- "Yes" --> LLM["Basic LLM Chain<br/>Gemini + Parser"]
    end

    subgraph S4["4. Slack Ops Alert"]
        LLM --> BLK["Build Slack<br/>Order Card"] --> SL["Slack #ecom-ops"]
    end

    ERR["workflow_error_handler.json<br/>Error Trigger -> Slack #ops-alerts"] -. "Error Workflow" .-> S3
```

## What's Included

| File | Purpose |
| :--- | :--- |
| `schema.sql` | PostgreSQL / Supabase schema (`shopify_orders`, `shopify_order_items`, unique order dedup constraint, `v_shopify_daily_lanes` view) |
| `workflow_shopify_order_ops.json` | Main workflow (raw-body HMAC check, immediate `200`/`401` response, Postgres CTE, Gemini brief/email draft, Slack Block Kit) |
| `workflow_error_handler.json` | Reusable error workflow posting Block Kit failure alerts to Slack `#ops-alerts` |
| `test_payloads.json` | 4 Shopify `orders/create` payloads: `FRAUD_HOLD`, `VIP`, `STANDARD`, and duplicate webhook replay |

## Design Notes & Gotchas

- **Raw-byte HMAC without `require('crypto')`:** re-serializing parsed JSON breaks Shopify HMAC verification because whitespace and key order can change. The Webhook node runs with `rawBody: true`, and n8n's built-in **Crypto** node (`binaryData: true`, `SHA256`, `base64`) hashes the untouched bytes using a secret stored inside an encrypted **Crypto account** credential — so it runs on stock Docker n8n without touching `NODE_FUNCTION_ALLOW_BUILTIN`, followed by a constant-time digest check.
- **Fast `200 OK` before DB & LLM calls:** Shopify times out webhooks after **5 seconds** and retries failed deliveries up to 19 times. `Respond 200 OK to Shopify` answers right after signature verification and then passes the item forward to Postgres, Gemini, and Slack.
- **Idempotency on Shopify retries:** Shopify webhooks are at-least-once. `ON CONFLICT (shopify_order_id) DO NOTHING` inside a single parameterized CTE (`$1..$23` array `queryReplacement`) blocks duplicate rows and suppresses duplicate Gemini calls and Slack alerts.
- **Token-conscious LLM usage:** `STANDARD` orders (~80–90% of volume) finish right after Postgres — Gemini only runs on new `VIP` or `FRAUD_HOLD` orders.
- **Customer-safe fraud emails:** the system prompt instructs Gemini never to accuse a buyer of fraud or mention risk scores — `FRAUD_HOLD` drafts ask politely to confirm shipping details before dispatch.

## Setup (Free Shopify Dev Store + Supabase + Docker n8n)

### 1. Database Schema
Run [`schema.sql`](./schema.sql) in your Supabase **SQL Editor** (safe to run inside the same Supabase project alongside other tables).

### 2. n8n Credentials
1. Import `workflow_error_handler.json` and `workflow_shopify_order_ops.json`.
2. Attach:
   - **Crypto account** (`Hmac Secret`): paste your Shopify Webhook signing secret *(found at the bottom of **Settings → Notifications → Webhooks** in Shopify Admin, or use `shpss_test_demo_secret_2026` for local signed tests)*.
   - **Postgres account**: Supabase **Session Pooler** (`aws-0-...pooler.supabase.com`, port `5432`, `SSL: Require`).
   - **Google Gemini (PaLM) API**: free key from Google AI Studio.
   - **Slack account**: bot with `chat:write` invited to your ops channels; replace `YOUR_SLACK_CHANNEL_ID` and `YOUR_SLACK_OPS_CHANNEL_ID`.
3. Link `Global Error Handler - Shopify Ops` under **Workflow Settings → Error Workflow**, then **Save → Publish**.

### 3. Connect a Free Shopify Development Store (Optional)
1. Create a free partner account at [partners.shopify.com](https://partners.shopify.com/) → **Stores → Add store → Create development store** (free indefinitely, no card needed).
2. Enable the **Bogus Gateway** under **Settings → Payments** for test checkouts.
3. Go to **Settings → Notifications → Webhooks → Create webhook**:
   - Event: **`Order creation`**, Format: **`JSON`**
   - URL: `https://your-n8n-domain.com/webhook/shopify-order-created`
4. Copy the *"Your webhooks will be signed with..."* secret into your n8n **Crypto account**.

### 4. Local Signed Test (No Shopify Store Needed)

Sign any test case from `test_payloads.json` with the exact same `Hmac Secret` stored in your n8n **Crypto account** (PowerShell example):

```powershell
$secret = "shpss_test_demo_secret_2026"
$data = Get-Content ".\test_payloads.json" -Raw | ConvertFrom-Json
$tc = $data.test_cases[0]
$rawBytes = [System.Text.Encoding]::UTF8.GetBytes(($tc.payload | ConvertTo-Json -Depth 8 -Compress))
$hmac = New-Object System.Security.Cryptography.HMACSHA256 (,[System.Text.Encoding]::UTF8.GetBytes($secret))
$sig = [Convert]::ToBase64String($hmac.ComputeHash($rawBytes))

Invoke-RestMethod -Method Post -Uri "http://localhost:5678/webhook/shopify-order-created" `
  -ContentType "application/json" `
  -Headers @{ "X-Shopify-Hmac-Sha256" = $sig; "X-Shopify-Shop-Domain" = $tc.shop_domain } `
  -Body $rawBytes
```

To verify `401 Unauthorized`, send `"X-Shopify-Hmac-Sha256" = "bad_signature"`.

| Test Case | HTTP | Lane | Supabase | Gemini + Slack |
| :--- | :--- | :--- | :--- | :--- |
| Tampered / missing signature | `401` | Rejected | Not touched | Not called |
| `fraud_hold_cross_border` | `200` | `FRAUD_HOLD` (`100/100`) | 1 order + 1 item | `[FRAUD HOLD]` card + verification draft |
| `vip_repeat_customer` | `200` | `VIP` (`0/100`) | 1 order + 2 items | `[VIP ORDER]` card + VIP thank-you draft |
| `standard_clean_order` | `200` | `STANDARD` (`0/100`) | 1 order + 1 item | Skipped (silent) |
| `duplicate_vip_replay` | `200` | Duplicate suppressed | 0 new rows | Skipped (silent) |
