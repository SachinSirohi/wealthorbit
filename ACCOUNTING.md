# Accounting rules and validation — 4.17.0

This release changes how the existing ledger is interpreted and how new statements are committed. It does not run a blanket historical reimport, rotate credentials, connect new mailboxes, or install itself on a device.

## Money movement

- A credit-card purchase is spending and increases card debt. A repayment reduces cash and debt without creating income or another expense.
- Monthly, annual, category and budget reporting use the same income/expense policy. Hidden rows and internal movements are excluded. Posted refunds reduce spending; an unlinked refund appears in its own category until categorized against the original purchase.
- Imported copies of a manually entered payment can be linked to its original transfer on both the bank and card sides. The imported evidence stays visible as a duplicate and no longer posts money. Ambiguous candidates are not selected automatically.
- Automatic transfer matching requires an unambiguous pair with internal-movement evidence on both legs. Salary/refunds, consumed rows, invalid directions, account/currency mismatches and ambiguous matches are rejected. LLM results are suggestions requiring review, regardless of confidence. Suggestions are deduplicated and candidate scanning rotates through the historical backlog.
- A matched transfer preserves the actual gross debit and actual received amount. An FX difference is not automatically another bank fee. For a manual transfer, the entered transfer amount and an explicitly entered additional fee are separate debits. Cross-currency transfers require the actual received amount.
- Linked card liabilities mirror the card account balance. They are not independently decremented each time the same payment is matched.
- Loan principal must be entered from evidence using **Reconciliation → Split loan principal / interest**. The bank pays the full instalment; only interest contributes to spending and only principal reduces the loan. Saving the same allocation twice does not reduce the loan twice. Legacy estimated allocations require review rather than another automatic deduction.

## Statement balances and imports

The statement closing balance is a dated observation. Current balance is that closing balance plus subsequent movements. A matched credit retains its own posting date when bank and card dates differ. Reapplying an anchor does not erase the stored discrepancy. Card overpayments retain their credit sign.

Extraction requests opening balance, closing balance, actual statement closing date and currency. Missing dates are not invented from email dates or the last transaction. If opening and closing figures are present, opening + credits − debits must equal closing (with the card sign convention applied). Invalid rows, contradictory currency, outliers and failed extraction windows stop replacement. Bank documents are processed in bounded, numbered windows without a fixed document-length cutoff. Brokerage parsing retains its existing window limits.

Parsing happens before the SQLite transaction. Supersession, restoring affected transfer links, inserts and anchors commit together. A failure rolls everything back. Earlier rows are retained in a local statement-history record before content-derived IDs are updated. Repeated identical lines receive occurrence-aware IDs; overlapping-window merging retains their multiplicity up to the largest count observed in a window.

Bank and card balances without evidence, inferred savings-pot balances, anchors older than 90 days and unexplained discrepancies are excluded from verified account totals and surfaced in Data Health. This deliberately exposes incompleteness instead of presenting an estimated amount as confirmed cash. The 90-day cutoff is currently a conservative fixed policy.

## Holdings

A holdings import requires an actual valuation date and a currency matching the brokerage account. Security identity uses account plus ISIN (or symbol when ISIN is absent). Quantities, prices and values are checked when supplied. Older snapshots cannot overwrite newer ones.

A partial snapshot updates listed positions only. Positions absent from a complete snapshot are set to zero only when its holdings reconcile to a stated portfolio total; records are retained. A complete zero-value snapshot can close an empty portfolio. Unknown cost basis is shown as unknown, including older imports which used first-observed market value as cost.

A trade statement cannot supply missing holdings. A CDSL/NSDL or broker holdings statement still needs to be connected/uploaded, correctly mapped and unlocked. Multi-account CAS documents should be split or mapped to the correct ownership scope; repeated identifiers and inconsistent totals are rejected rather than silently combined.

## Privacy and migration

PDF password exceptions are sanitized before logging, queue persistence and diagnostics export. Previously stored password-bearing queue errors are sanitized when the repository opens. This does not erase old logs or rotate a previously exposed API key.

Schema v11 adds one nullable `loan_principal` column. Existing financial rows are not rewritten by the migration. A migration regression verifies that a v10 ledger retains its transaction amounts and account data.

## Validation and remaining data work

153 tests cover the original import rules and new extraction/accounting invariants (multi-account sections, MIME attachment handling, PDF pages, resumable windows, queue leases), plus: repayments, duplicate suppression, directions, ambiguity, FX amounts, refund/year boundaries, dated anchors, rollback, repeated line identities, holdings lifecycles, loan allocation and migration. Static analysis should retain only the two existing underscore lint infos in the onboarding screen.

Before repairing a real ledger, keep an encrypted backup and inspect account/statement evidence. Prior automatic matches and inferred fee rows need review; this release does not guess which were wrong. Password-blocked or incorrectly mapped sources still need the correct credentials/account selection. No original bank PDFs were used as new regression fixtures for this release.

This is an integrity correction to the current schema. A full posting-journal migration to integer minor units, security trade lots/corporate actions, broker cash reconciliation and historical price/FX services remain separate extensions. Statement valuations are not live market prices, and a verified closing balance does not establish that every historical transaction has been imported.


## Multi-account PDF extraction (4.16.0)

- Read every PDF MIME attachment, including unnamed inline PDFs. An unreadable/download-failed attachment prevents the email from being marked complete. Notifications and tax invoices are skipped; invoice totals are not balances.
- Keep printed bank/card accounts and named Saving Spaces separate. Identity uses institution, currency, account kind and printed reference; Spaces also include their name because they may share an IBAN. Existing unbound mapped accounts/pots can be adopted; distinct references create distinct accounts. Account labels expose the detected section/type.
- Merge numbered source rows across windows, retaining repeated purchases on different lines and rejecting conflicting evidence. Carry account-header, preceding and following context into each window. Preserve PDF page boundaries and flag textless pages instead of silently dropping them.
- Validate each account's complete activity independently before one atomic document import. Explicit balance-only summaries can anchor a Space without inventing its missing activity. Salary and savings interest are income; moving money between owned accounts is excluded from income/spending. When both sides are printed, retain both observations for reconciliation instead of manufacturing another leg.
- Identify bank PDFs by SHA-256 content and mapped account, so separate attachments/emails cannot supersede each other's history. Local extraction checkpoints resume completed windows after network failures; invalid merged output clears checkpoints so a retry can correct it.
- Foreground queue drain and background workers share an expiring database lease. Only the lease holder recovers abandoned processing rows. Deadline pauses keep work pending and request a continuation; actual failures consume retry attempts. Each bank window and brokerage network window observes the drain deadline. Clients and owned databases close in cleanup, and diagnostics refresh after processing.

Validation uses synthetic combined Wio documents, MIME messages and a generated two-page PDF. The available phone sample was a tax invoice, not the user's combined statement; the original combined PDF and live mailbox/background operation still need device validation. Scanned/image PDFs need OCR, which this release does not add. No phone screen was controlled and no build was installed or published. Existing incomplete history must be re-extracted after installation; this code change alone does not rewrite the phone database.


## Systemic repairs (4.18.0)

- Explicit bank-side credit-card payment narrations are forced out of income and reconciled only when a unique card-side credit exists. Generic autopay remains untouched.
- Transactions more than two days in the future are quarantined, not deleted. False survey/insurance statement sources are detached and their unprocessed queue rows are skipped.
- Credit-card accounts sharing a bank-account label receive a `Card` suffix. This is a label repair only.
- Reference-free subscription notices with identical provider, title, amount and currency and due dates within seven days are combined. Distinct bill references never merge; superseded observations remain in History.
- Gmail statement discovery uses All Mail. Version 4.18 resets the historical-discovery marker once so archived statement mail receives the same three-year scan as new installations.
- Indian pension and demat sources normalize their brokerage accounts to INR. A holdings statement with individually valid positions but an inconsistent statement-level total is imported as a labelled partial snapshot. Empty trade statements receive an explained empty result instead of a failure. Partial or empty documents cannot close positions omitted from that document, and the original evidence remains recoverable.

## Daily finance inbox (4.17.0, schema v12)

Open **Home → envelope icon → Finance inbox**. Daily analysis and reminders are enabled for the connected mailbox configuration; the inbox has independent switches. The feature uses the shared AI router: configured Gemini first, with the self-hosted Qwen endpoint/key as a per-request fallback. It analyses all newly discovered messages, including unrelated messages, and reads text-based PDF attachments. Gmail uses All Mail (including archived messages); non-Gmail providers currently use INBOX. Spam/trash are not scanned separately. No email is marked read, deleted, sent or acted on through a payment link.

The first discovery covers 30 days. **Find policies and bills in older emails** offers 90/365/1095-day discovery. Already processed emails remain deduplicated. Work is keyed by mailbox, folder, UIDVALIDITY and UID, with cursor advancement and queue insertion in one database transaction. Interrupted extraction resumes saved windows. Failed/partial messages remain visible and retry up to five attempts, with explicit retry available. A rebuilt mailbox is flagged rather than fetching old UIDs from the new namespace. The worker has an eight-minute budget (20 minutes for manual scanning), requests continuations and releases downloaded MIME bodies after each email. A scan lease prevents competing drains.

`FinanceMailJobs` holds extraction status and observations. `FinanceObligations` holds bills/actions, evidence, corrections and optional bank-payment links. Neither creates nor modifies a ledger transaction. Repeated reminders group using explicit provider, account/bill references and billing cycle; policy/account references alone never combine different renewals. A unique bill reference can match a receipt that omits the account number. Ambiguous references, missing fields, low confidence and partial/mismatched receipts require review. Late reminders cannot reopen a settled bill; a changed amount is flagged. Every observation retains source-email information and a checked source quotation. Email content is treated as data, not instructions.

Bank matching requires a unique reference, amount, currency and a nearby posting date, with one-to-one matching. Amount-only matches require the user's selection. If a linked bank payment becomes inactive or its amount/currency changes, the obligation returns to review and preserves the earlier evidence identifier. Users can correct title, amount, currency, due date and status; confirming paid does not post another expense. Corrections retain earlier data/evidence. A later matching receipt can settle a corrected bill while keeping its corrected metadata.

Reminders support an initial 3/7/14-day lead, one day before, on the due date and once afterward. Scheduled auto-debits ask for sufficient funds before the date and confirmation afterward; missing receipts never imply a failed payment. Bills more than 14 days overdue remain in the summary/inbox without individual historical-backfill alerts. Reminder delivery is serialized and deduplicated by obligation, due date, amount and stage. The daily summary includes payment totals, next action titles, overdue/confirmation and review counts, and extraction gaps. Summary refresh does not consume notification delivery. Notification taps open the finance inbox, including after app unlock.

Upcoming totals cover 7/30/90 days, separated by currency and excluding settled/review items. They are known obligations, not a complete future-cash forecast. Future monthly/yearly obligations are not fabricated from an inferred recurrence; they require email evidence. Existing SIP records retain their separate reminder mechanism. Notification and background execution times are controlled by Android, not an exact-time server scheduler.

Validation covers synthetic messages/obligations, receipt and bank matching, reminder deduplication, historical discovery, model-output checkpoints, schema migration and a phone-sized Flutter widget test. No live mailbox or live self-hosted model evaluation was run for this feature, and no APK was installed. Scanned PDF/image and other unsupported attachment formats need manual review/OCR; body-derived items remain visible when an attachment fails. The feature needs real-mail/device validation after installation before treating its coverage as complete.
