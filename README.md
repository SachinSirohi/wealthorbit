# WealthOrbit

A personal finance app for people whose money lives in more than one country — built around a UAE/India life, with accounts in AED and INR, cards on both sides, and investments in Indian brokers and depositories.

It reads your bank and card statements straight from your inbox, turns them into a single ledger, and works out net worth, cash flow, savings rate and emergency-fund runway across currencies.

**Source version:** 4.17.0 (unreleased finance inbox, extraction and accounting changes; see [ACCOUNTING.md](ACCOUNTING.md)).

**Published release:** [v4.19.0](https://github.com/SachinSirohi/wealthorbit/releases/latest) · Android · Flutter

---

## What it does

**Statement import** — connects to your mailbox over IMAP, finds statement emails from the last three years, opens the PDFs (trying your saved passwords), and extracts account sections with an LLM. Every PDF attachment is considered, including inline PDFs. Combined statements keep current accounts, credit cards and named Saving Spaces separate, with their own currency and dated closing balance. Interrupted bank-statement extraction resumes from saved windows; incomplete or unreadable content is surfaced for review.

**Finance inbox** — daily analysis of new email bodies and PDF attachments using the AI engine you configured (your own self-hosted model by default). Tracks policy premiums, SIPs, bills, subscriptions and important actions separately from the ledger. Includes payment reminders, a daily summary, source-email links, manual corrections and 7/30/90-day payment totals. Open the envelope icon on Home. Gmail scanning includes All Mail; other providers use INBOX. See the implementation notes in [ACCOUNTING.md](ACCOUNTING.md).

**Accounts and balances** — every account is anchored to the closing balance its latest statement reports, so the balance you see is the bank's number, not a running total that drifts. Credit cards, savings pots (Wio Saving Spaces and similar) and brokerage accounts are modelled separately.

**Reconciliation** — unambiguous, evidenced own-account transfers and card repayments are excluded from income and spending. FX transfers retain actual sent/received amounts without inventing fees. Manual payment duplicates are suppressed, refunds reduce spending, and loan principal/interest can be split explicitly. AI matches require review.

**Dashboard and coach** — net worth, cash flow by month, savings rate, budget use and emergency fund, plus a monthly financial-health report written by an LLM from numbers the app computes itself. The coach refuses to score a month that has too little data.

**Data Health** — a coverage grid showing which months each account actually has, which balances a statement has confirmed, and which senders are blocked and why. A ledger with gaps otherwise looks exactly like a complete one.

**Also** — real estate (rental P&L, exit rules), goals linked to assets, SIP and dividend tracking, liabilities with EMI tracking, XIRR/SIP/EMI calculators, PDF reports, encrypted backups.

---

## Privacy — what leaves your device

Being precise about this matters more than sounding reassuring.

| Data | Where it goes |
|---|---|
| Your ledger (accounts, transactions, balances) | Stays on the device, in a local SQLite database. **The database is not encrypted.** |
| API keys, email app password, PDF passwords | Stay on the device, in the platform keystore via `flutter_secure_storage` (encrypted). |
| **Statement text** | **Sent to an LLM for extraction.** By default that is a self-hosted, OpenAI-compatible model service (the model runs on the owner's desktop; the address is set in the app) and nothing else. Google Gemini is used only if you add a Gemini key and select "Google Gemini first". |
| Finance inbox email bodies and extracted PDF text | Sent to the same engine you chose for statements. Parsed obligations, evidence and processing checkpoints are stored in the local database. |
| Coach snapshots, transfer-matching candidates, chat questions and any image you attach in chat | Sent to the same engine: monthly aggregates for the coach, and candidate transaction rows for transfer matching. |
| Your email | Read over IMAP from the phone. Nothing is relayed through a WealthOrbit server — there isn't one. |

Nothing is stored on a WealthOrbit server, but statement contents do leave the device to be read. If that is not acceptable, don't connect a mailbox; PDFs can be uploaded manually, though they are extracted the same way.

---

## Getting started

### Prerequisites

- Flutter SDK 3.10 or later
- An Android device or emulator (the app is developed and tested on Android)
- A Gmail account with an [app password](https://myaccount.google.com/apppasswords) for IMAP
- An API key for an OpenAI-compatible Chat Completions service (the app defaults to the author's self-hosted Muse service), or a [Google AI Studio](https://aistudio.google.com/apikey) key for Gemini

### Set up

```bash
git clone https://github.com/SachinSirohi/wealthorbit.git
cd wealthorbit
flutter pub get
dart run build_runner build --delete-conflicting-outputs
```

### Configure the AI

No key is built into the app — this repository is public, and a key compiled into an APK can be read out of it. Everything is set on the phone under **Settings → WealthOrbit AI**:

| Setting | Default |
|---|---|
| Provider | Custom OpenAI-compatible API (Chat Completions only) |
| Base URL | `https://api.sachinsirohi.com/v1` |
| Model ID | `muse-glimmer-1.5-30b` (shown as Muse Glimmer 1.5) |
| Reasoning effort | `low` (`medium`, `high`, `xhigh` available) |
| API key | Typed in by you. Encrypted with an Android Keystore key, never logged, never written to a backup. |

**Test connection** sends a small real completion, because a model can be listed without being loaded. The model runs on a desktop, so that machine, its model service and its tunnel must be up.

With this engine selected the app talks to it alone: if it is unreachable, the request fails and says so. Google Gemini is optional — add a key in the same screen and choose "Google Gemini first" to use it.

### Run

```bash
flutter run
```

---

## Building a release

```bash
flutter build apk --release
```

Output: `build/app/outputs/flutter-apk/app-release.apk`

Release builds are signed and shrunk (R8). Signing reads `android/key.properties`, which is gitignored; without it the build falls back to debug signing so it still runs. Install over an existing copy with `adb install -r` — a signature mismatch fails safely rather than wiping data.

Signed APKs for every version are attached to the [GitHub releases](https://github.com/SachinSirohi/wealthorbit/releases).

---

## Testing

```bash
flutter analyze
flutter test
```

102 tests cover the import guards: amount plausibility and the outlier rule, statement date parsing across bank formats, card-versus-bank detection, savings-pot recognition, merchant categorisation, card-repayment classification, salary protection, retry classification, LLM model rotation, and the reconciliation money engine. Each encodes a rule that was once wrong and silently corrupted or discarded real data.

`flutter analyze` currently reports two pre-existing lint infos in `password_collection_screen.dart` and no warnings or errors.

---

## How statement import works

```
IMAP mailbox
  → discovery (subject + attachment search over 3 years)
  → statement_queue (one row per email, namespaced by mailbox)
  → fetch PDF → open with saved passwords (tries every known one)
  → classify the document: credit card or bank statement
  → route to the matching account (creating it if needed)
  → split text into overlapping windows → LLM extraction (the engine chosen in AI settings)
  → dates parsed, types normalised, currency checked, duplicates skipped
  → savings-pot movements become transfers; card credits become repayments
  → anchor the account to the statement's closing balance
  → after the batch: re-anchor, categorise, match transfers, refresh the coach
```

The queue drains a batch at a time in the background every six hours, or on **Sync Now**, and stops cleanly at a deadline so a long backlog never outlasts the Android job window.

---

## Project layout

```
lib/
  core/            import rules with no I/O: dates, amounts, statement kind,
                   savings pots, merchant categories
  data/
    database/      Drift schema (v11) and generated code
    repositories/  app_repository.dart — every read and write
    services/      IMAP, PDF, LLM router, statement processor, background
                   jobs, reconciliation, coach, diagnostics
  features/        one folder per screen
test/              regression tests for the import rules and money engine
tools/             check_secrets.sh — run before every commit
```

Contributor notes — how to build, release and debug, and the decisions behind the import rules — are kept in local `instruction.md` and `memory.md` files, which `.gitignore` deliberately excludes from this public repository.

---

## Licence

No licence file is included in the repository yet.
