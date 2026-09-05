# Document Intake & Batch Processing Pipeline — Design & Implementation Plan

## 1. Concept Validation

The requested workflow is a **Mailroom / Document Intake Automation Pipeline** — distinct from the existing AI sentiment/triage pipeline already in this project. Today, the system treats every inbound email as a *conversational* item to sentiment-classify and reply to. The new concept instead treats inbound email as a **document delivery transaction**: validate the sender, validate the payload (attachments), normalize every attachment into a single merged PDF, persist it to storage, and track the outcome of each transaction end-to-end with full audit logging.

Validation of the requirement, gap-by-gap:

| # | Your Requirement | Validation | Notes / Refinement |
|---|---|---|---|
| 1 | Parent table entry + Batch ID from mail-prefix defined in Admin Settings | ✅ Sound | Batch ID must be unique & sortable — recommend `{PREFIX}-{MAILBOXTYPE}-{YYYYMMDD}-{SEQ}` |
| 2 | Domain validation → auto-reply if invalid, log in sub-table + parent status | ✅ Sound, already partially exists (`AllowedDomain` model) | Reuse/extend existing domain whitelist instead of building a new one |
| 3 | Skip reply if sender has auto-reply/OOO enabled | ✅ Sound | Detect via `Auto-Submitted` / `X-Autoreply` headers, not just a DB flag |
| 4 | No attachment → auto-reply "no attachment" + log | ✅ Sound | Must not trigger for pure informational/ack emails (configurable) |
| 5 | Attachments → create batch/attachment tracking table | ✅ Sound | One row per **file**, linked to the batch (1 batch : N files) |
| 6 | Restrict extensions (.pdf, .doc/.docx, .tiff) & size, configurable per integration | ✅ Sound | Store as CSV or JSON list on the integration + a `max_file_size_mb` |
| 7 | Detect password-protected/encrypted files → reply + log | ✅ Sound | Must check **before** conversion attempt (PDF `/Encrypt` dict, OLE encryption flag for `.doc`) |
| 8 | Convert all valid attachments → PDF → merge into 1 PDF, append an email-metadata cover/trailer page | ✅ Sound | Conversion engine differs per file type — needs a small internal conversion service |
| 9 | Store merged PDF locally now, pluggable to Azure Blob later | ✅ Sound | Use a **storage abstraction interface** so swapping providers requires zero business-logic changes |
| 10 | Success → update parent + sub table, move source email to a "Success" mail folder | ✅ Sound | "Move to folder" = Gmail label swap / IMAP `MOVE`, not literal filesystem move |
| 11 | Failure → update sub table, move source email to a "Failed" mail folder | ✅ Sound | Same mechanism as #10, opposite label |
| 12 | Notify client system with a status payload (success/failed) | ✅ Sound | Implement as an outbound **webhook callback** fired on every terminal state (SUCCESS/REJECTED/FAILED), reusing the exact JSON contract supplied — see §4 |

**Overall: the concept is valid and implementable.** It requires new database tables, a new attachment-conversion service layer, a storage abstraction, and extensions to the existing Admin → Integration settings screen. It does **not** conflict with the existing sentiment/reply pipeline — it should run as a **separate, parallel pipeline** keyed off the same integration, with a per-integration toggle (`processing_mode = conversation | document_intake | both`) so the two engines don't double-process the same message.

---

## 1.1 Implementation Readiness Assessment

**Verdict: Not yet ready to start coding — the plan is complete, but 0% of the new schema/services exist in the codebase today.** Nothing here is blocked; it is a "green field build on top of a working foundation." Here is exactly what's reusable vs. what's net-new:

| Building Block | Status | Detail |
|---|---|---|
| Domain allow-list (`AllowedDomain` model + router) | ✅ **Exists, reusable as-is** | [backend/app/models/email.py](backend/app/models/email.py), [backend/app/routers/domains.py](backend/app/routers/domains.py) |
| OAuth token encryption (`app/utils/crypto.py`) | ✅ **Exists, reusable as-is** | Will encrypt `callback_auth_header` the same way |
| Gmail send/reply (`gmail_send.py`) | ✅ **Exists, reusable as-is** | Powers all four auto-reply scenarios (domain/no-attachment/invalid-type/encrypted) |
| Gmail sync/poller (`gmail_sync.py`) | ⚠️ **Exists but needs extension** | Currently only creates `Email` rows for the conversational pipeline; needs a `processing_mode` branch to also create `email_batches` rows and extract attachments (today attachments are not even downloaded, only body text) |
| AI sentiment/category/emotion services | ✅ **Exist, reusable as-is** | `analyze_sentiment()`, `classify_email()`, `detect_emotions()` — see §1.2 redesign below |
| PDF/DOC/TIFF conversion | ❌ **Does not exist** | No `pikepdf`, `reportlab`, `msoffcrypto-tool`, `Pillow`, or LibreOffice dependency currently installed ([backend/requirements.txt](backend/requirements.txt)) |
| Storage abstraction (local/Azure Blob) | ❌ **Does not exist** | No `storage/` module or `azure-storage-blob` dependency today |
| Batch numbering / sequence generator | ❌ **Does not exist** | Needs a concurrency-safe counter (open question §11.3) |
| `email_batches` / `email_batch_events` / `email_batch_attachments` / `email_batch_callbacks` tables | ❌ **Does not exist** | Net-new models + Alembic migration required |
| Mailbox label/folder move (Gmail "Success"/"Failed") | ❌ **Does not exist** | Current sync only ever marks messages read (`_mark_message_read`), never relabels |
| Outbound client callback (`httpx` POST + retry) | ⚠️ **Partially reusable** | `httpx` and `tenacity` are already project dependencies (used nowhere yet for outbound webhooks) — no code to adapt, but no new pip install needed either |
| Sensitive-data / PII detection | ❌ **Does not exist** | Net-new capability — proposed in §1.2 |
| Admin UI for new integration fields | ❌ **Does not exist** | [frontend/src/app/(main)/integrations/page.tsx](frontend/src/app/(main)/integrations/page.tsx) has no fields for batch prefix, extensions, callback URL, etc. |

**Blocking prerequisites before Phase 1 can start:**
1. Decide the answers to the 10 open questions in §11 (folder-label naming, batch-sequence strategy, attachments payload shape, etc.) — these affect schema column choices.
2. Approve the new pip dependencies in §7 (LibreOffice headless in particular affects the Docker image — [backend/Dockerfile](backend/Dockerfile) will need an `apt-get install libreoffice` layer).
3. Confirm whether this pipeline runs against the **same** Gmail integration rows as today's sentiment pipeline (with `processing_mode` switch) or a **new** integration type entirely — this plan assumes the former.

Once those 3 items are confirmed, Phase 1 (schema + admin settings) can begin immediately — there are no code conflicts with the existing conversational pipeline.

---

## 1.2 Redesign: AI-Augmented Analysis (Sentiment, Category & Sensitivity)

You asked whether the existing AI module can be reused for sentiment, category, and sensitive-data analysis. **Yes — and it should be**, rather than building a second, separate NLP stack. Redesign:

### 1.2.1 Reuse As-Is (zero new AI infrastructure needed)
The document-intake pipeline runs the **exact same three services** already used by the conversational pipeline, against the **email body text** of the incoming batch (not the attachment content):

| Service | Function | Applied To | New Use in This Pipeline |
|---|---|---|---|
| [backend/app/services/sentiment_analyzer.py](backend/app/services/sentiment_analyzer.py) | `analyze_sentiment(text)` | Email body | Flags an irate/urgent submission even when the *documents* themselves are fine — routes to a priority review queue |
| [backend/app/services/classifier.py](backend/app/services/classifier.py) | `classify_email(text)` | Email body + subject | Reused as `email_type` classification input (e.g. distinguishing a genuine document submission from a complaint-with-attachment) |
| [backend/app/services/emotion_detector.py](backend/app/services/emotion_detector.py) | `detect_emotions(text)` | Email body | Same urgency/anger/concern signal already computed for the conversational pipeline |

**No changes needed to these three files.** They are called from the new `document_intake/pipeline.py` orchestrator exactly the way [backend/app/routers/emails.py](backend/app/routers/emails.py) already calls them — same function signatures, same return dataclasses (`SentimentResult`, `ClassificationResult`, `EmotionResult`).

### 1.2.2 Net-New: Sensitive Data (PII) Detector

There is currently **no PII/sensitive-content detection anywhere in the codebase.** This is a genuinely new service, proposed as:

```
backend/app/services/document_intake/
└── sensitive_data_detector.py
```

**Two-tier detection strategy (mirrors the existing classifier's "regex-first, LLM-fallback" pattern in `classifier.py`):**

1. **Tier 1 — Deterministic regex/pattern scan (fast, free, always runs):**
   - Email addresses, phone numbers, SSN-like patterns (`\d{3}-\d{2}-\d{4}`), credit-card-like sequences (Luhn-validated), IBAN/bank account patterns, government-ID patterns (passport/driver's license formats).
   - Runs against both the **email body** and the **extracted plain text of each converted PDF** (post-conversion, pre-merge) using `pypdf`'s text extraction.
2. **Tier 2 — LLM-based contextual classification (optional, only when Tier 1 finds nothing conclusive or `AI_SENSITIVITY_DEEP_SCAN=True`):**
   - Reuses the existing `app.services.ai_client.get_ai_client()` / `get_model()` factory (same Ollama/OpenAI dual-backend already powering `classifier.py` and `reply_generator.py`) — **no new AI provider integration required**.
   - Prompts the model to classify document sensitivity into `public | internal | confidential | restricted` and to flag categories like `financial`, `medical`, `legal`, `identity`.

**Dataclass mirrors the existing pattern exactly:**
```python
@dataclass
class SensitivityResult:
    sensitivity_level: str          # public | internal | confidential | restricted
    contains_pii: bool
    pii_types: list[str]            # ["email", "ssn", "credit_card", ...]
    confidence: float
```

### 1.2.3 Schema Additions to Support AI Analysis (extends §3.2 `email_batches`)

| Column | Type | Notes |
|---|---|---|
| `sentiment` | `VARCHAR(20)` | From `analyze_sentiment()` — reuses existing `sentiment_options` lookup table |
| `sentiment_score` | `NUMERIC(5,4)` | Same as existing `EmailAnalysis.sentiment_score` |
| `primary_emotion` | `VARCHAR(50)` | From `detect_emotions()` |
| `email_category` | `VARCHAR(50)` | From `classify_email()` — reuses existing `category_options` lookup table |
| `sensitivity_level` | `VARCHAR(20)` | `public` \| `internal` \| `confidential` \| `restricted` — from new `sensitive_data_detector.py` |
| `contains_pii` | `BOOLEAN` | Quick-filter flag for dashboards/queries |
| `pii_types_json` | `JSONB` | `["email", "ssn", "credit_card"]` etc. |
| `ai_model_version` | `VARCHAR(50)` | Same pattern as existing `EmailAnalysis.model_version` (dynamic via `get_model()`) |

> These columns are **additive** to the batch record from §3.2 — they do not replace or duplicate the existing `emails` / `email_analyses` tables used by the conversational pipeline. A single inbound message can appear in both pipelines' tables if `processing_mode="both"` is configured on the integration.

### 1.2.4 New Event Type & Routing Behavior

- Add `SENSITIVE_DATA_DETECTED` to the `event_type` enum in §3.3 `email_batch_events` — logged (not necessarily rejecting) whenever `contains_pii=True` or `sensitivity_level in ("confidential", "restricted")`.
- **This does not block processing by default** — sensitive documents still get converted, merged, and stored normally (that is the point of the pipeline). It is a **visibility/compliance flag**, not a rejection gate, unless a future policy explicitly says "reject/quarantine restricted documents" (flagged as an open question below).
- The client callback payload (§4.1) gains an optional extension field so downstream systems can react:
  ```json
  "emailInfo": {
      ...,
      "sensitivityLevel": "confidential",
      "containsPii": true
  }
  ```
  This is additive and backward-compatible with the exact contract you supplied — existing consumers ignoring unknown fields are unaffected.

### 1.2.5 Updated Workflow Position

The AI analysis step slots in **after successful validation, in parallel with document conversion** (it does not gate success/failure — a sensitive or negative-sentiment email still gets processed and stored, just flagged):

```mermaid
flowchart LR
    A[Validation Passed<br/>attachments OK, not encrypted] --> B[Convert & Merge PDF<br/>Phase 4]
    A --> C[AI Analysis: sentiment/category<br/>reuse existing services]
    A --> D[Sensitivity Scan: PII/regex + optional LLM]
    B --> E[Update email_batches<br/>+ AI/sensitivity columns]
    C --> E
    D --> E
    E --> F{contains_pii or restricted?}
    F -- Yes --> G[Log SENSITIVE_DATA_DETECTED event]
    F -- No --> H[Continue to Storage + Success]
    G --> H
```

### 1.2.6 New Dependency (only one, everything else is reused)

| Library | Purpose |
|---|---|
| *(none required for Tier 1 regex detection — pure Python `re`)* | |
| *(Tier 2 LLM reuses existing `openai` SDK already in `requirements.txt`)* | |

No new AI SDK, no new vector database, no new model hosting is required — this redesign deliberately maximizes reuse of the AI investment already made in the conversational pipeline.

---

## 2. High-Level Architecture

```mermaid
flowchart TD
    A[Client sends email with/without attachments] --> B[Email Poller / Webhook captures message]
    B --> C[Create Parent Batch Entry<br/>Status = RECEIVED]
    C --> D{Domain Allowed?}
    D -- No --> D1[Auto-reply: Domain not permitted]
    D1 --> D2[Sub-table log: DOMAIN_REJECTED]
    D2 --> D3[Update parent status = REJECTED]
    D3 --> ZFail[Move email to Failed folder]

    D -- Yes --> E{Sender Auto-Reply/OOO detected?}
    E -- Yes --> E1[Skip auto-reply send, log NOTE]
    E -- No --> F{Has Attachments?}
    E1 --> F

    F -- No --> F1[Auto-reply: No attachment found]
    F1 --> F2[Sub-table log: NO_ATTACHMENT]
    F2 --> F3[Update parent status = REJECTED]
    F3 --> ZFail

    F -- Yes --> G[Create batch_attachments rows<br/>batchno, filename, docType, receiveddate]
    G --> H{Extension & Size Allowed?<br/>per Integration Settings}
    H -- No --> H1[Auto-reply: File type/size not supported]
    H1 --> H2[Sub-table log: INVALID_FILE_TYPE]
    H2 --> H3[Update parent status = REJECTED]
    H3 --> ZFail

    H -- Yes --> I{File Password-Protected / Encrypted?}
    I -- Yes --> I1[Collect filenames + receiveddate]
    I1 --> I2[Auto-reply: Password-protected file(s) found]
    I2 --> I3[Sub-table log: ENCRYPTED_FILE]
    I3 --> I4[Update parent status = REJECTED]
    I4 --> ZFail

    I -- No --> J[Convert each attachment to PDF]
    J --> K[Merge all PDFs + append Email Metadata trailer page]
    I -- No --> J2[AI Analysis: sentiment/category/emotion<br/>+ Sensitivity/PII scan]
    K --> L[Store merged PDF<br/>Local Disk / Azure Blob via Storage Adapter]
    J2 --> M
    L --> M[Update parent status = SUCCESS<br/>Update batch_attachments + AI/sensitivity columns]
    M --> ZSuccess[Move email to Success folder]

    K -.conversion error.-> N[Update sub-table status = FAILED + error reason]
    N --> ZFail

    ZSuccess --> O[Fire Client Callback Webhook<br/>processResultStatusCode=SUCCESS]
    ZFail --> P[Fire Client Callback Webhook<br/>processResultStatusCode=REJECTED/FAILED]
```

---

## 3. Database Design

### 3.1 Admin Setting Changes — `email_integrations` (extend existing table)

New columns added to the existing `EmailIntegration` model so this ties into the current Admin → Integrations screen instead of creating a parallel config surface:

| Column | Type | Purpose |
|---|---|---|
| `batch_prefix` | `VARCHAR(10)` | Short code used to build Batch IDs, e.g. `CLM`, `INV` |
| `mailbox_type` | `VARCHAR(10)` | `PROD` \| `UAT` \| `DEV` |
| `processing_mode` | `VARCHAR(20)` | `conversation` \| `document_intake` \| `both` (default `conversation` to preserve existing behavior) |
| `allowed_extensions` | `VARCHAR(100)` | CSV, e.g. `pdf,doc,docx,tiff,tif` |
| `max_file_size_mb` | `INTEGER` | Per-file size cap (e.g. 25) |
| `auto_reply_no_attachment` | `BOOLEAN` | Toggle "no attachment" auto-reply |
| `auto_reply_invalid_domain` | `BOOLEAN` | Toggle domain-rejection auto-reply (may already want ON always) |
| `success_folder_label` | `VARCHAR(100)` | Gmail label / IMAP folder name for processed-OK emails |
| `failed_folder_label` | `VARCHAR(100)` | Gmail label / IMAP folder name for failed emails |
| `storage_provider` | `VARCHAR(20)` | `local` \| `azure_blob` (extensible) |
| `callback_webhook_url` | `TEXT` | Client endpoint to POST the status payload to (nullable — disabled when empty) |
| `callback_auth_header` | `TEXT` | Optional bearer token / API key sent as `Authorization` header (store encrypted, like OAuth tokens) |
| `callback_enabled` | `BOOLEAN` | Master on/off switch for §4 notifications, independent of `callback_webhook_url` being set |

### 3.2 New Table — `email_batches` (Parent Table)

| Column | Type | Notes |
|---|---|---|
| `id` | `SERIAL PK` | |
| `batch_no` | `VARCHAR(60)` UNIQUE | e.g. `CLM-PROD-20260905-000123` |
| `message_id` | `VARCHAR(512)` | RFC Message-ID header |
| `conversation_id` | `VARCHAR(512)` | Thread/Conversation ID (Gmail threadId / Outlook conversationId) |
| `integration_id` | `INTEGER FK → email_integrations.id` | Which mailbox received it |
| `mailbox_type` | `VARCHAR(10)` | Denormalized snapshot: PROD/UAT/DEV at time of receipt |
| `email_type` | `VARCHAR(30)` | `inbound_document` \| `auto_reply` \| `bounce` \| `unknown` |
| `sender_email` | `VARCHAR(255)` | |
| `recipient_email` | `VARCHAR(255)` | Parsed from the `To` header at capture time — populates `emailInfo.toEmail` in the §4.1 callback without a raw-MIME join |
| `subject` | `TEXT` | |
| `received_datetime` | `TIMESTAMPTZ` | |
| `status` | `VARCHAR(30)` | `RECEIVED`→`VALIDATING`→`PROCESSING`→`SUCCESS`/`REJECTED`/`FAILED` |
| `status_reason` | `TEXT` | Human-readable reason for current status |
| `attachment_count` | `INTEGER` | Quick count for dashboards |
| `merged_pdf_path` | `TEXT` | Final storage path/URL once merged |
| `processed_at` | `TIMESTAMPTZ` | |
| `created_at` / `updated_at` | `TIMESTAMPTZ` | |

Indexes: `batch_no` (unique), `message_id` (unique — idempotency guard), `status`, `received_datetime`.

### 3.3 New Table — `email_batch_events` (Sub-Table / Audit Log — covers items #2, #3, #4, #7, #11)

One row per validation/processing event so the full lifecycle of a batch is traceable.

| Column | Type | Notes |
|---|---|---|
| `id` | `SERIAL PK` | |
| `parent_batch_id` | `INTEGER FK → email_batches.id` | |
| `batch_no` | `VARCHAR(60)` | Denormalized for fast lookup/log search |
| `event_type` | `VARCHAR(40)` | `DOMAIN_REJECTED` \| `AUTO_REPLY_SKIPPED` \| `NO_ATTACHMENT` \| `INVALID_FILE_TYPE` \| `ENCRYPTED_FILE` \| `CONVERSION_ERROR` \| `MERGE_SUCCESS` \| `STORAGE_SUCCESS` \| `EMAIL_MOVED` \| `CALLBACK_SENT` \| `CALLBACK_FAILED` \| `SENSITIVE_DATA_DETECTED` |
| `related_filename` | `VARCHAR(255)` | Nullable — populated for file-level events (#7) |
| `reply_sent` | `BOOLEAN` | Whether an auto-reply was dispatched for this event |
| `reply_message_id` | `VARCHAR(512)` | Message-ID of the sent auto-reply, for traceability |
| `details` | `JSONB` | Free-form structured payload (error text, extension found, size, etc.) |
| `created_at` | `TIMESTAMPTZ` | |

### 3.4 New Table — `email_batch_attachments` (covers item #5)

| Column | Type | Notes |
|---|---|---|
| `id` | `SERIAL PK` | |
| `parent_batch_id` | `INTEGER FK → email_batches.id` | |
| `batch_no` | `VARCHAR(60)` | Denormalized |
| `batch_source_filename` | `VARCHAR(255)` | Original filename as received |
| `doc_type` | `VARCHAR(20)` | Detected extension/type: `pdf`, `doc`, `docx`, `tiff` |
| `file_size_bytes` | `INTEGER` | |
| `received_date` | `TIMESTAMPTZ` | |
| `is_encrypted` | `BOOLEAN` | Result of password/encryption check |
| `converted_pdf_path` | `TEXT` | Path of the intermediate per-file converted PDF (pre-merge), nullable |
| `status` | `VARCHAR(20)` | `PENDING` \| `CONVERTED` \| `SKIPPED_ENCRYPTED` \| `SKIPPED_INVALID_TYPE` \| `FAILED` \| `MERGED` |
| `status_reason` | `TEXT` | |
| `created_at` | `TIMESTAMPTZ` | |

### 3.5 New Table — `email_batch_callbacks` (Client Notification Delivery Log — covers §4)

| Column | Type | Notes |
|---|---|---|
| `id` | `SERIAL PK` | |
| `parent_batch_id` | `INTEGER FK → email_batches.id` | |
| `batch_no` | `VARCHAR(60)` | Denormalized |
| `process_result_status_code` | `VARCHAR(20)` | `SUCCESS` \| `REJECTED` \| `FAILED` (mirrors `email_batches.status`) |
| `process_result_message` | `TEXT` | Snapshot of `status_reason` at send time |
| `payload_json` | `JSONB` | Full exact payload sent (see §4.1) — kept for audit/replay |
| `webhook_url` | `TEXT` | Destination used for this attempt |
| `http_status_code` | `INTEGER` | Response code from client endpoint |
| `attempt_no` | `SMALLINT` | 1, 2, 3… for retry tracking |
| `delivered` | `BOOLEAN` | True once a `2xx` response is received |
| `error_detail` | `TEXT` | Captured exception/timeout text on failure |
| `created_at` | `TIMESTAMPTZ` | |

### 3.6 Entity Relationship Summary

```mermaid
erDiagram
    email_integrations ||--o{ email_batches : "receives"
    email_batches ||--o{ email_batch_events : "logs"
    email_batches ||--o{ email_batch_attachments : "contains"
    email_batches ||--o{ email_batch_callbacks : "notifies"
```

---

## 4. Client Callback / Status Notification

Every batch that reaches a terminal state (`SUCCESS`, `REJECTED`, or `FAILED`) fires an outbound webhook to the client-supplied `callback_webhook_url` (per-integration, §3.1), using the exact contract you provided. This replaces/supplements the mail auto-reply — the auto-reply talks to the *sender*, this webhook talks to the *client's downstream system* (e.g. their Logic App / Power Automate flow).

### 4.1 Payload Contract

```json
{
    "processResultStatusCode": "STATUS",
    "processResultMessage": "STATUS REASON",
    "emailInfo": {
        "emailAccount": "@{triggerOutputs()?['body/toRecipients']}",
        "emailSubject": "@{triggerOutputs()?['body/subject']}",
        "fromEmail": "@{triggerOutputs()?['body/from']}",
        "toEmail": "@{triggerOutputs()?['body/toRecipients']}",
        "noOfAttachments": "@{outputs('Attachments_length')}",
        "attachments": "@{body('Join')}",
        "emailDate": "@{variables('var Current Date')}"
    }
}
```

### 4.2 Field Mapping (Logic-App expression → Internal Source of Truth)

| Payload Field | Source in this system |
|---|---|
| `processResultStatusCode` | `email_batches.status` → mapped to `SUCCESS` \| `REJECTED` \| `FAILED` |
| `processResultMessage` | `email_batches.status_reason` (e.g. `"Domain not permitted"`, `"Password-protected file(s) found"`, `"Merged and stored successfully"`) |
| `emailInfo.emailAccount` | The integrated mailbox address that received it → `email_integrations.email_address` |
| `emailInfo.emailSubject` | `email_batches.subject` |
| `emailInfo.fromEmail` | `email_batches.sender_email` |
| `emailInfo.toEmail` | `email_batches.recipient_email` (see §3.2) |
| `emailInfo.noOfAttachments` | `email_batches.attachment_count` |
| `emailInfo.attachments` | Array built from `email_batch_attachments` rows: `[{filename, docType, sizeBytes, status}]` (join equivalent) |
| `emailInfo.emailDate` | `email_batches.received_datetime` (ISO-8601) |

### 4.3 `processResultStatusCode` Value Mapping

| Internal `email_batches.status` | Outbound `processResultStatusCode` | Typical `processResultMessage` |
|---|---|---|
| `SUCCESS` | `SUCCESS` | `"Merged PDF generated and stored successfully"` |
| `REJECTED` (domain) | `FAILED` | `"Sender domain not permitted as per policy"` |
| `REJECTED` (no attachment) | `FAILED` | `"No attachment found to process"` |
| `REJECTED` (invalid type/size) | `FAILED` | `"Attachment file type/size not supported"` |
| `REJECTED` (encrypted) | `FAILED` | `"Password-protected/encrypted file(s) found: <filenames>"` |
| `FAILED` (conversion/merge/storage error) | `FAILED` | `"Document conversion failed: <reason>"` |

> Only two client-facing codes are used (`SUCCESS` / `FAILED`) even though the system internally tracks a richer `REJECTED` vs `FAILED` distinction — keeps the client contract simple while `processResultMessage` carries the actual reason. If the client needs to distinguish rejection categories programmatically, consider adding an optional `rejectionCategory` field (extension, not a breaking change).

### 4.4 Delivery Mechanics

- **Trigger point:** immediately after the pipeline reaches a terminal status (Phase 6, alongside the folder-move step), not before — so retries never re-move the source email.
- **Transport:** `httpx.post(callback_webhook_url, json=payload, headers={"Authorization": callback_auth_header} if set, timeout=10s)`.
- **Retry policy:** up to 3 attempts with exponential backoff (`1s, 5s, 15s`) on network error or non-2xx response; every attempt recorded as a row in `email_batch_callbacks` (§3.5).
- **Failure isolation:** a failed callback delivery **never** flips the batch's own `status` back to `FAILED` — it only logs `CALLBACK_FAILED` in `email_batch_events`. The document processing outcome and the notification delivery are independent concerns.
- **Idempotency:** safe to re-fire manually from the batch detail screen (§6 reprocess endpoint gets a sibling `POST /api/document-intake/batches/{batch_no}/resend-callback`).
- **Security:** `callback_webhook_url` and `callback_auth_header` stored per integration; `callback_auth_header` encrypted at rest using the same `app/utils/crypto.py` Fernet helper already used for OAuth tokens.

### 4.5 New Service Module

```
backend/app/services/document_intake/
└── client_callback_notifier.py   # Builds payload (§4.1), posts via httpx, retries, logs to email_batch_callbacks
```

---

## 5. Processing Workflow — Step-by-Step Mapping to Requirements

| Step | Requirement | Implementation Component |
|---|---|---|
| 1 | Parent entry + Batch ID | `BatchIdGenerator` service → format `{batch_prefix}-{mailbox_type}-{YYYYMMDD}-{seq:06d}`; insert `email_batches` row with `status=RECEIVED` |
| 2 | Domain validation + auto-reply | Reuse existing `AllowedDomain` table + `_send_domain_rejection`-style sender; insert `email_batch_events(event_type=DOMAIN_REJECTED)`; set parent `status=REJECTED` |
| 3 | Auto-reply/OOO detection | Inspect headers `Auto-Submitted: auto-replied`, `X-Autoreply`, `X-Autorespond`; if matched → skip sending our auto-reply, log `AUTO_REPLY_SKIPPED`, continue processing normally |
| 4 | No attachment check | If parsed MIME has zero non-inline attachments → auto-reply "no attachment to process", log `NO_ATTACHMENT`, `status=REJECTED` |
| 5 | Attachment tracking table | For every attachment found, insert one `email_batch_attachments` row before any conversion begins |
| 6 | Extension/size allow-list | Read `allowed_extensions` + `max_file_size_mb` from the owning `email_integrations` row; reject files outside policy per-file (not per-email) |
| 7 | Password/encryption detection | `pikepdf`/`PyPDF2` `.is_encrypted` check for PDFs; `msoffcrypto-tool` check for `.doc`/`.docx`; on hit → mark attachment `SKIPPED_ENCRYPTED`, collect filenames, single consolidated auto-reply listing all affected files, log `ENCRYPTED_FILE` |
| 8 | Convert + merge + trailer page | `DocumentConversionService` (per-type converters) → `PdfMergeService` appends a generated "Email Metadata" page (From/To/Subject/Body/Received Date) as the **last page** using `reportlab` |
| 9 | Storage | `StorageAdapter` interface with `LocalDiskStorageAdapter` (default) and `AzureBlobStorageAdapter` (config-toggle, not built day 1 but interface reserved) |
| 10 | Success path | Update `email_batches.status=SUCCESS`, `merged_pdf_path`, `processed_at`; call `MailboxFolderService.move_to_success()` |
| 11 | Failure path | Update `email_batch_attachments.status=FAILED` + reason; parent `status=FAILED`; `MailboxFolderService.move_to_failed()` |
| 12 | Client notification | After step 10 or 11 completes, `ClientCallbackNotifier.send()` builds the §4.1 payload and posts it to `callback_webhook_url`; result logged to `email_batch_callbacks` |

---

## 6. New Service Modules (Backend)

```
backend/app/services/document_intake/
├── __init__.py
├── batch_id_generator.py      # Sequential batch numbering per prefix/mailbox_type/day
├── domain_validator.py        # Wraps existing AllowedDomain + auto-reply dispatch
├── autoreply_detector.py      # Header-based OOO/auto-submitted detection
├── attachment_extractor.py    # Pulls attachments out of the raw MIME message
├── file_policy_validator.py   # Extension + size allow-list enforcement
├── encryption_checker.py      # PDF/DOC password & encryption detection
├── conversion/
│   ├── pdf_passthrough.py     # .pdf -> .pdf (validate/normalize only)
│   ├── doc_to_pdf.py          # .doc/.docx -> .pdf (LibreOffice headless / docx2pdf)
│   └── tiff_to_pdf.py         # .tiff/.tif -> .pdf (Pillow)
├── pdf_merger.py               # Merge N PDFs + append metadata trailer page
├── sensitive_data_detector.py  # Tier-1 regex/PII scan + Tier-2 optional LLM sensitivity classification (§1.2.2)
├── storage/
│   ├── base.py                 # StorageAdapter ABC (save, read, delete, get_url)
│   ├── local_disk.py           # Default implementation
│   └── azure_blob.py           # Future/config-gated implementation
├── mailbox_folder_service.py   # Gmail label swap / IMAP move to Success|Failed
├── client_callback_notifier.py  # Builds §4.1 payload, posts via httpx, retries, logs to email_batch_callbacks
└── pipeline.py                  # Orchestrator tying all the above into one flow
```

New DB models file: `backend/app/models/document_intake.py` containing `EmailBatch`, `EmailBatchEvent`, `EmailBatchAttachment`, `EmailBatchCallback`.

New router: `backend/app/routers/document_intake.py` exposing:
- `GET /api/document-intake/batches` — paginated list with filters (status, mailbox_type, date range)
- `GET /api/document-intake/batches/{batch_no}` — full batch detail incl. attachments + events + callback delivery history
- `GET /api/document-intake/batches/{batch_no}/download` — download merged PDF
- `POST /api/document-intake/batches/{batch_no}/reprocess` — manual retry for FAILED batches
- `POST /api/document-intake/batches/{batch_no}/resend-callback` — manually re-fire the client webhook (§4.4)
- Admin settings extension endpoints under existing `/api/integrations/{id}` PATCH to update the new columns (§3.1), including `callback_webhook_url` / `callback_auth_header` / `callback_enabled`

---

## 7. Required New Dependencies

| Library | Purpose |
|---|---|
| `pikepdf` or `PyPDF2`/`pypdf` | PDF encryption detection, page merge, **and plain-text extraction for the sensitivity scanner (§1.2.2)** |
| `reportlab` | Generate the email-metadata trailer page as PDF |
| `msoffcrypto-tool` | Detect password-protected `.doc`/`.docx` |
| `docx2pdf` (Windows/COM) **or** LibreOffice headless (`soffice --headless --convert-to pdf`) cross-platform | `.doc`/`.docx` → PDF conversion |
| `Pillow` | `.tiff`/`.tif` → PDF conversion |
| `azure-storage-blob` | Future Azure Blob storage adapter (installed but unused until enabled) |
| `httpx` | Already a project dependency — reused for outbound client callback POSTs |
| `tenacity` | Already a project dependency — reused for callback retry/backoff |
| *(no new AI package)* | Sentiment/category/emotion/sensitivity analysis all reuse the existing `openai` SDK + `app.services.ai_client` dual-backend (Ollama/OpenAI) already in `requirements.txt` — see §1.2 |

> **Recommendation:** Use LibreOffice headless in a container for `.doc/.docx` conversion — it is cross-platform, license-free, and avoids Windows-only COM automation, keeping parity with the existing Dockerized deployment.

---

## 8. Configuration Additions (`backend/app/config.py`)

```python
# ── Document Intake Pipeline ──────────────────────────────────
DOCUMENT_INTAKE_STORAGE_PROVIDER: str = "local"   # local | azure_blob
DOCUMENT_INTAKE_LOCAL_PATH: str = "./storage/document_intake"
AZURE_BLOB_CONNECTION_STRING: str = ""
AZURE_BLOB_CONTAINER_NAME: str = "email-document-intake"
LIBREOFFICE_BIN_PATH: str = "soffice"
DOCUMENT_INTAKE_DEFAULT_MAX_FILE_SIZE_MB: int = 25
DOCUMENT_INTAKE_DEFAULT_ALLOWED_EXTENSIONS: str = "pdf,doc,docx,tiff,tif"

# ── AI Analysis & Sensitivity Scanning (reuses existing Ollama/OpenAI client) ──
AI_SENSITIVITY_DEEP_SCAN: bool = False   # Enable Tier-2 LLM sensitivity classification (§1.2.2)
AI_SENSITIVITY_BLOCK_RESTRICTED: bool = False   # If True, restricted-sensitivity batches are held instead of auto-stored

# ── Client Callback Notification ──────────────────────────────
CALLBACK_TIMEOUT_SECONDS: int = 10
CALLBACK_MAX_RETRIES: int = 3
CALLBACK_RETRY_BACKOFF_SECONDS: str = "1,5,15"
```

---

## 9. Status State Machine

```mermaid
stateDiagram-v2
    [*] --> RECEIVED
    RECEIVED --> VALIDATING
    VALIDATING --> REJECTED: domain invalid / no attachment / bad file type / encrypted
    VALIDATING --> PROCESSING: all checks passed
    PROCESSING --> SUCCESS: merge + storage OK
    PROCESSING --> FAILED: conversion/merge/storage error
    REJECTED --> [*]
    SUCCESS --> [*]
    FAILED --> [*]
```

> Note: callback delivery (§4) is a side-effect fired *on entry* to `REJECTED`, `SUCCESS`, or `FAILED` — it is intentionally not modeled as its own state so a slow/failing client endpoint never blocks or reverses the batch's own terminal status.

---

## 10. Phase-Wise Implementation Plan

### **Phase 1 — Foundation: Schema, Admin Settings & Batch Numbering**
- Add new columns to `email_integrations` (§3.1) + Alembic migration.
- Create `email_batches`, `email_batch_events`, `email_batch_attachments` tables + migration.
- Build `batch_id_generator.py` with a per-prefix/day sequence (DB-backed counter to guarantee uniqueness under concurrency).
- Extend Admin → Integrations UI/form to configure: batch prefix, mailbox type, processing mode, allowed extensions, max file size, folder labels, storage provider.

### **Phase 2 — Validation Chain: Domain, Auto-Reply Detection, Attachment Presence**
- Wire parent-table creation into the existing Gmail sync poller (or new IMAP-based fetcher) as the very first step upon message capture.
- Integrate domain validation using the existing `AllowedDomain` table; on failure send auto-reply + log event + reject batch.
- Implement `autoreply_detector.py` header inspection to suppress our own auto-replies to bots/OOO senders.
- Implement "no attachment" detection + auto-reply + event logging.

### **Phase 3 — Attachment Policy & Security Checks**
- Implement `attachment_extractor.py` to pull raw attachment bytes/filenames from MIME payload.
- Create one `email_batch_attachments` row per file immediately after extraction.
- Implement `file_policy_validator.py` (extension allow-list + size cap sourced from the owning integration).
- Implement `encryption_checker.py` for PDFs (pikepdf) and Office docs (msoffcrypto-tool); consolidate all encrypted filenames into a single client auto-reply; log `ENCRYPTED_FILE` per file.

### **Phase 4 — Conversion, Merge & Metadata Trailer Page**
- Build per-type converters: PDF passthrough/normalize, DOC/DOCX→PDF (LibreOffice headless), TIFF→PDF (Pillow).
- Build `pdf_merger.py`: merge all converted PDFs in original attachment order, then append a generated trailer page containing From, To, Subject, Body (plain-text), Received Date.
- Handle and log conversion failures per-file without aborting the whole batch unless ALL files fail.

### **Phase 5 — AI Analysis Integration (Sentiment, Category & Sensitivity)**
- Add `sentiment`, `sentiment_score`, `primary_emotion`, `email_category`, `sensitivity_level`, `contains_pii`, `pii_types_json`, `ai_model_version` columns to `email_batches` (§1.2.3) + Alembic migration.
- Wire the existing `analyze_sentiment()`, `classify_email()`, `detect_emotions()` calls (zero code changes to those files) into `document_intake/pipeline.py` immediately after validation passes.
- Build `sensitive_data_detector.py` (§1.2.2): Tier-1 regex/PII scan against email body + extracted PDF text (via `pypdf` text extraction); Tier-2 optional LLM classification gated by `AI_SENSITIVITY_DEEP_SCAN`.
- Log `SENSITIVE_DATA_DETECTED` event when `contains_pii=True` or `sensitivity_level` is `confidential`/`restricted`; this is a flag, not a rejection, unless `AI_SENSITIVITY_BLOCK_RESTRICTED=True`.

### **Phase 6 — Storage Abstraction & Success/Failure Finalization**
- Implement `StorageAdapter` interface + `LocalDiskStorageAdapter` (writes to `DOCUMENT_INTAKE_LOCAL_PATH/{mailbox_type}/{yyyy}/{mm}/{batch_no}.pdf`).
- Stub `AzureBlobStorageAdapter` behind `DOCUMENT_INTAKE_STORAGE_PROVIDER=azure_blob` flag (no-op / not required for go-live).
- Implement `mailbox_folder_service.py`: Gmail label-based move (`removeLabelIds: INBOX`, `addLabelIds: <Success/Failed label id>`) and equivalent IMAP `COPY`+`STORE \\Deleted`+`EXPUNGE` for generic IMAP mailboxes.
- Finalize parent/sub-table updates for both SUCCESS and FAILED terminal states.

### **Phase 7 — Client Callback Notification**
- Add `callback_webhook_url`, `callback_auth_header` (encrypted), `callback_enabled` to `email_integrations` (§3.1) + Alembic migration.
- Create `email_batch_callbacks` table (§3.5) + migration.
- Build `client_callback_notifier.py`: constructs the exact §4.1 payload (including the optional `sensitivityLevel`/`containsPii` extension fields from §1.2.4) from the batch/attachment rows, POSTs via `httpx` with `CALLBACK_TIMEOUT_SECONDS`, retries per `CALLBACK_MAX_RETRIES`/`CALLBACK_RETRY_BACKOFF_SECONDS`, records every attempt.
- Wire the notifier as the final step after both the SUCCESS path (Phase 6) and every REJECTED/FAILED exit point (Phases 2–6), so 100% of terminal batches notify the client exactly once (plus manual/automatic retries).
- Add `resend-callback` endpoint and surface callback delivery history (status, attempts, last error) in the batch detail view.

### **Phase 8 — API, Dashboard & Operational Tooling**
- Build `document_intake.py` router (list/detail/download/reprocess/resend-callback endpoints).
- Build a frontend "Document Intake" section: batch list with status filters, batch detail drawer (attachments + event timeline + callback delivery log + AI/sensitivity badges), manual reprocess/resend-callback buttons for FAILED batches.
- Add monitoring metrics: batches per status per day, average processing time, top rejection reasons, callback delivery success rate, sensitive-document volume trend.

### **Phase 9 — Hardening & Production Readiness**
- Idempotency guard: unique constraint on `message_id` prevents duplicate batch creation on poller re-runs.
- Retry policy for transient conversion/storage failures (e.g., LibreOffice timeout) before marking `FAILED`.
- Load test with large attachments (multi-file, near max-size) to validate merge performance and memory footprint.
- Security review: virus/malware scan hook point before conversion (optional integration with ClamAV) — flagged as a future enhancement, not required for MVP.
- Dead-letter handling: after `CALLBACK_MAX_RETRIES` is exhausted, surface the batch in an "Undelivered Notifications" admin view for manual follow-up.
- Validate Tier-2 LLM sensitivity classification latency/cost impact on overall batch processing time before enabling `AI_SENSITIVITY_DEEP_SCAN` by default.

---

## 11. Open Questions / Decisions Needed Before Build — RESOLVED & IMPLEMENTED

All 10 questions have been answered and implemented in the codebase.

1. **Auto-reply templates** — ✅ **Resolved: dedicated `email_templates` table.** Implemented in [backend/app/models/document_intake.py](backend/app/models/document_intake.py) (`EmailTemplate`) with per-integration override + global default fallback, rendered via [backend/app/services/document_intake/template_renderer.py](backend/app/services/document_intake/template_renderer.py) (HTML, `$placeholder` substitution). CRUD exposed at `/api/document-intake/templates`.
2. **"Move to folder" semantics** — ✅ **Resolved: label name configurable per integration at connection time.** `success_folder_label` / `failed_folder_label` columns on `email_integrations`, settable via `PATCH /api/integrations/{id}` ([backend/app/routers/integrations.py](backend/app/routers/integrations.py)); [backend/app/services/document_intake/mailbox_folder_service.py](backend/app/services/document_intake/mailbox_folder_service.py) creates the Gmail label on first use if it doesn't exist.
3. **Sequence collision handling** — ✅ **Resolved: client-supplied `batch_prefix` + `CURRENTDATE` + zero-padded sequence** (e.g. `CRS-PROD-20260905-000001`), backed by a DB row-lock counter (`batch_sequences` table, [backend/app/services/document_intake/batch_id_generator.py](backend/app/services/document_intake/batch_id_generator.py)) — safe under concurrent pollers.
4. **Encrypted-file password retry** — ✅ **Resolved: no retry — reject directly.** Encrypted/password-protected files immediately reject the batch and notify the client; no in-band password resubmission flow (matches original design, no code change needed).
5. **Retention** — ✅ **Resolved: periodic archival, per-client configurable in Admin Settings.** `retention_days` column on `email_integrations` (default 90); [backend/app/services/document_intake/retention_service.py](backend/app/services/document_intake/retention_service.py) runs as a daily background task (`RETENTION_CHECK_INTERVAL_SECONDS`) that deletes the stored merged PDF and flags the batch `is_archived=True` once `processed_at` exceeds the configured window, preserving the audit trail.
6. **Callback endpoint per integration vs. global** — ✅ **Resolved: per integration.** `callback_webhook_url` / `callback_auth_header` / `callback_enabled` remain per-`email_integrations` row, settable via `PATCH /api/integrations/{id}`.
7. **`attachments` array shape** — ✅ **Resolved: default (JSON array of objects)** — `[{filename, docType, sizeBytes, status}]`, as originally proposed in §4.2.
8. **Callback failure escalation** — ✅ **Resolved: yes, raise an internal ops alert.** [backend/app/services/document_intake/ops_alert_service.py](backend/app/services/document_intake/ops_alert_service.py) broadcasts an in-app `ops_alert` notification and optionally posts to a Slack/Teams webhook (`OPS_ALERT_WEBHOOK_URL`) once `CALLBACK_MAX_RETRIES` is exhausted; wired into [backend/app/services/document_intake/client_callback_notifier.py](backend/app/services/document_intake/client_callback_notifier.py).
9. **Sensitivity policy** — ✅ **Resolved: flag-and-continue is sufficient for MVP.** `AI_SENSITIVITY_BLOCK_RESTRICTED` remains `False` by default (already the implemented behavior — no human-review holding queue needed for MVP).
10. **Tier-2 LLM cost/latency** — ✅ **Resolved: synchronous is acceptable.** `detect_sensitivity()` is awaited in-line within the pipeline before storage (already the implemented behavior); revisit only if production latency metrics show it's a bottleneck.


