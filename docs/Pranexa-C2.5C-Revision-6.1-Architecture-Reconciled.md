# Pranexa C2.5C — Revision 6: Consolidated Corrected Contract

**Status:** Architecture-reconciled design baseline; implementation, migration, and production approval remain pending.  
**Baseline:** `C2.5C-Revision-5-Final.md`  
**Scope:** Atomic chat-request lifecycle, concurrency, archive/deletion coordination, backend contract, and verification gates.

> **Authorization boundary:** This document is a design specification only. It does not authorize SQL execution, migration application, Python/repository edits, Git operations, Docker changes, hosted Supabase changes, or deployment. Those require separate explicit authorization.

---

## 0. Revision 6 authority and interpretation

This document consolidates Revision 5 with the corrected lock protocol and the subsequent lifecycle decisions recorded during the architecture review.

1. This Revision 6 document supersedes conflicting Revision 5 wording where this document explicitly changes it.
2. All Revision 5 details not explicitly changed here remain requirements, including function signatures, canonical hash construction and vectors, state shapes, response-size limits, HTTP mappings, retention periods, and the verification matrix.
3. The lock order in Section 8 of Revision 5 (`reservation → lease → conversation → messages`) is **superseded**. The normative order is shared user guard → request advisory lock → conversation advisory lock → fresh read → conversation row (when required) → reservation row → lease row → messages/completion. Archive and account deletion have the coordinator-specific ordering defined in Sections 8–9; they must not invert this order.
4. “Exactly once” means exactly-once logical persistence for a request identity. It does **not** mean exactly-once Gemini invocation. A provider call may be repeated after a crash or an ambiguous database outcome unless a stronger external-provider idempotency mechanism is separately established.
5. A committed `CLAIMED` result is the only authorization to invoke Gemini for that attempt. A reserve result of `RETRY_REQUIRED`, an expired lease, or an unknown claim-commit result is not authorization.
6. No design statement in this document is evidence that hosted Supabase roles, grants, constraints, triggers, pooler identity, or Auth deletion semantics have been verified.

## 0.1 Accepted architecture decisions (30 November 2026)

The following are the accepted working decisions for implementation planning; they do not waive the verification gates below:

1. **User deletion safety:** use `private.user_lifecycle_guards`, with shared locks for normal lifecycle/archive/cleanup operations and an exclusive lock for account deletion.
2. **Concurrency:** enforce one global lock protocol, with coordinator-specific archive and account-deletion behavior that does not invert the protocol.
3. **Conversation archive:** use `conversation_archived` as an explicit terminal reservation failure code/outcome; completed replay remains available.
4. **Idempotency:** identify by authenticated user plus stable request UUID; compare canonical payload hash first; return completed stored results before archive rejection.
5. **Permanent deletion:** keep archive as the normal user action; treat hard deletion as a separate retention-gated purge and account deletion as a separately coordinated operation.

## 1. Goals and non-goals

### 1.1 Goals

The lifecycle must support:

- Same authenticated user + same request UUID + exact canonical payload replay.
- Same user/request UUID with a different canonical payload returns `PAYLOAD_MISMATCH`.
- Completed requests replay the persisted completion without creating another logical completion.
- At most five successfully committed generation claims for a request; no sixth claim.
- One active generation per existing conversation.
- Lease fencing so stale workers cannot renew, fail, or complete a newer claim.
- Recovery after retryable provider failure or lease expiry using the original request ID and exact original payload.
- Atomic persistence of the user message, assistant message, completion record, and lease removal.
- Safe coordination with conversation archive, conversation hard deletion, account deletion, and bounded metadata cleanup.
- No Gemini generation while a database transaction is open.

### 1.2 Non-goals / explicit limitations

- Exactly-once external Gemini execution is not guaranteed.
- A lease cannot cancel an already-running Gemini call.
- Status reads are not linearizable with concurrent archive/deletion; they are read-only MVCC observations.
- No queue or background worker is introduced by this contract.
- No direct browser/API deletion path may bypass the required coordinators.
- This contract does not assert production safety before all gates in Section 15 pass.

## 2. Identity, canonical payload, and request rules

### 2.1 Request identity

Reservation identity is `(user_id, request_id)`. The authenticated user identity is derived only from FastAPI's verified Supabase-auth result. It is never accepted from the client request body.

A retry/recovery must use the same request UUID and identical canonical payload. A changed payload under the same request UUID returns `PAYLOAD_MISMATCH` before any alternate conversation is looked up, locked, or disclosed.

### 2.2 Canonical SHA-256

SHA-256 input is the concatenation of:

1. UTF-8 bytes for `PRANEXA-CHAT-V1`.
2. Four-byte unsigned big-endian message byte length.
3. Exact UTF-8 message bytes.
4. One-byte mode ID: `explain=1`, `learn=2`, `solve=3`.
5. One-byte conversation marker: `0` for NULL; `1` followed by 16 UUID network-order bytes when present.

Exclude user ID and request ID. Do not trim, normalize, case-fold, or otherwise rewrite the message. Reject whitespace-only messages, invalid modes, invalid UUIDs, and invalid Unicode encoding. Frontend trimming must not alter the canonical payload.

Python and PostgreSQL implementations must independently match these vectors:

| Message | Mode | Conversation | Expected SHA-256 |
|---|---|---|---|
| `Hello` | explain | NULL | `0b5e0fccdf5d1af3497077e31608cbd334c4b2f98f0cb624353aadd7a654eb60` |
| `Hello` | learn | `123e4567-e89b-12d3-a456-426614174000` | `66b9778e048200e93ddd1aaae14bdbe7c74d5b41ed7c391dc49c97e5e6497331` |
| `café` | learn | `00000000-0000-4000-8000-000000000001` | `96f5355976cf867db748dc78a9de05ea5af896593754326dad4b3d353efa2429` |

Responses must satisfy both limits: at most 100,000 Unicode code points and at most 400,000 UTF-8 bytes. Python encodes strictly and rejects invalid Unicode. PostgreSQL verifies `server_encoding='UTF8'` and applies equivalent checks. Unsupported encoding fails closed.

## 3. Reservation states and invariants

### 3.1 State shapes

- **Pending:** pending message, claim token, and lease expiry are set; attempt count is 1–5; reservation mirrors match the lease row.
- **Retryable failed:** `failure_code='ai_unavailable'`, attempts 1–4, `failed_at=NULL`; pending message/token/expiry cleared; no lease.
- **Terminal generation failure:** `failure_code='generation_failed'`, `failed_at` set; pending fields cleared; no lease.
- **Terminal exhaustion:** `failure_code='attempts_exhausted'`, attempt count 5, `failed_at` set; pending fields cleared; no lease.
- **Archived request:** `failure_code='conversation_archived'`, `failed_at` set; pending fields cleared; no lease. This is terminal and is used only when archive invalidates a pending or retryable-failed request.
- **Completed:** pending/failure fields cleared; completed conversation ID, user-message ID, assistant-message ID, response, and completion timestamp set; no lease.
- **Archived conversation:** `archived_at` is set on the conversation. In the same archive transaction, pending and retryable-failed reservations targeting it transition to the explicit terminal reservation outcome `conversation_archived`; completed and already-terminal reservations retain their existing outcomes. Archive is therefore both a conversation lifecycle state and, for affected in-flight requests, a terminal request outcome.

Completion and failure atomically delete the matching lease. A stale/expired token cannot mutate a newer generation.

### 3.2 Attempts and lease rules

- Initial reservation and initial claim are atomic; the committed initial claim count is 1.
- Maximum successfully committed claims is 5. No sixth claim is possible.
- Attempts increment only when a new claim transaction successfully commits.
- A known rolled-back claim does not consume an attempt.
- If claim commit outcome is unknown, the attempt may have committed and may have consumed an attempt. The caller must not invoke Gemini because it did not receive a confirmed committed `CLAIMED`.
- Lease duration is 60 seconds; worker renews every 15 seconds.
- An active claim does not increment the attempt count.
- Only the original request identity and exact payload can recover an expired or retryable-failed request.
- A different request targeting a conversation with a lease receives `CONVERSATION_BUSY`, even if that lease has expired. A different request never replaces the token.
- Browser disconnect is not abandonment.
- Lease fencing prevents stale database writes but cannot stop an external Gemini call already in progress.

### 3.3 Attempt-five rules

- `ai_unavailable` on an active attempt 5 atomically persists `attempts_exhausted`, sets database `failed_at`, clears pending fields, and deletes the lease.
- Expired pending attempt 5 is reported by read-only status as effective `ATTEMPTS_EXHAUSTED` with `failed_at=NULL`; a subsequent original-request reserve/claim persists terminal exhaustion.
- A stored retryable-failed row at attempt 5 is invalid. It must produce a sanitized invariant/protocol error and must never become `RETRY_REQUIRED`, `ATTEMPTS_EXHAUSTED`, or authorize a claim.
- `generation_failed` is terminal on any attempt and is never relabeled as exhaustion.
- No sixth generation claim is allowed.

### Transaction boundaries and lifecycle execution

All mutating lifecycle operations must execute within their own short, top-level PostgreSQL transaction at `READ COMMITTED` isolation.

This requirement applies to reservation creation, claiming, completion, failure handling, archive, cleanup, and account-deletion Phase A.

#### 1. Transaction scope

- Each lifecycle RPC must execute as one independent top-level transaction.
- Do not combine multiple lifecycle RPC operations into one caller-managed transaction.
- Do not keep a database transaction open while calling Gemini or another external service.
- Do not perform network requests, external provider calls, or other potentially long-running operations while lifecycle locks are held.
- All transaction-scoped advisory locks and row locks must be released when the transaction commits or rolls back.
- Each operation must commit all of its related database changes atomically or roll them all back.

#### 2. READ COMMITTED revalidation

Lifecycle coordinators must not rely on an earlier non-locking read as proof that a reservation, lease, conversation, or lifecycle guard remains eligible.

When the lock protocol requires a fresh read:

1. Acquire the required advisory and row locks in the prescribed order.
2. Issue a separate SQL statement under `READ COMMITTED`.
3. Re-read the canonical database records.
4. Revalidate ownership, identity, state, request hash, claim token, lease expiry, and other applicable eligibility conditions.
5. Perform mutations only after the required conditions have been verified.

Do not replace a required fresh statement with a stale application-side result or an earlier snapshot.

#### 3. Claim commit before provider invocation

The backend may invoke Gemini only after it has independently confirmed that the claim transaction committed successfully and the request is in the expected claimed state.

The required sequence is:

1. Call the claim lifecycle RPC.
2. Wait for the database transaction to finish.
3. Confirm successful commit and the expected `CLAIMED` result, including the valid claim metadata required by the contract.
4. Only then invoke Gemini outside the database transaction.
5. Submit the provider result to the appropriate completion or failure lifecycle RPC.

The backend must never invoke Gemini merely because it sent a claim request or received an intermediate response before commit confirmation.

#### 4. Lost or ambiguous commit acknowledgement

If the backend loses the connection, times out, or receives an ambiguous result while a lifecycle transaction may be committing, it must treat the transaction outcome as unknown.

In particular:

- Do not assume that the transaction rolled back.
- Do not assume that the transaction committed.
- Do not invoke Gemini when the claim commit outcome is unknown.
- Do not generate a new request UUID to work around the uncertainty.
- Do not create a second logical request or bypass the idempotency protocol.

Reconcile the original operation using the same user identity, request UUID, and request hash through the authorized lifecycle protocol.

Only after the backend establishes the canonical committed request state may it decide whether provider invocation is permitted.

If reconciliation cannot establish a safe state, return a sanitized retryable or indeterminate error according to the API contract. Do not guess.

#### 5. Provider execution and recovery

Gemini execution is outside the database transaction and cannot be made atomic with PostgreSQL by this contract.

The backend must therefore:

- Preserve the original request UUID and request hash across retries.
- Use the stored reservation and claim state as the source of truth.
- Submit provider results only through the authorized completion or failure lifecycle RPC.
- Respect claim tokens, lease validity, terminal states, and replay rules.
- Never overwrite a completed result with a later provider response.
- Never invoke the provider for a request known to be completed or terminal.

A provider timeout or ambiguous provider response must be handled according to the existing retry and failure policy. It must not be treated as proof that the provider did not process the request.

#### 6. Transaction verification

Verify the transaction boundaries using database tests and backend integration tests.

Tests must establish that:

- Each lifecycle RPC commits or rolls back its complete set of database changes.
- Locks are released on both commit and rollback.
- Required fresh reads occur after lock acquisition.
- No provider invocation occurs before confirmed claim commit.
- An ambiguous claim commit does not trigger provider invocation.
- Reconciliation uses the original request UUID and request hash.
- Concurrent operations cannot bypass the documented lock order or terminal-state rules.
## 5. Outcomes and exact NULL shapes

`N` means every column not explicitly named is NULL. All results include a non-NULL `outcome`.

- `CLAIMED`: count, token, expiry set; all other fields NULL.
- `IN_PROGRESS`: count and expiry set, no token; all other fields NULL.
- `RETRY_REQUIRED` from retryable-failed source: count and `failure_code='ai_unavailable'`; `failed_at=NULL`; all other fields NULL.
- `RETRY_REQUIRED` from expired-pending source at attempts 1–4: count set; failure code NULL; `failed_at=NULL`; all other fields NULL.
- Both `RETRY_REQUIRED` shapes require subsequent claim with original request ID and identical payload. Neither authorizes Gemini.
- Stored retryable-failed attempt 5: sanitized invariant/protocol error; no permitted `RETRY_REQUIRED` or `ATTEMPTS_EXHAUSTED` shape.
- `RECOVERY_AVAILABLE`: count and expired expiry set; all other fields NULL.
- `RENEWED`: count and new expiry set; all other fields NULL.
- `FAILED_RETRYABLE`: count and `ai_unavailable`; failed_at NULL; claim/lease/completion fields NULL.
- `FAILED_TERMINAL`: count, `generation_failed`, failed_at set; claim/lease/completion fields NULL.
- `CONVERSATION_ARCHIVED`: count, `failure_code='conversation_archived'`, `failed_at` set; pending/claim/lease/completion fields NULL. This outcome is returned for a request terminalized by archive.
- `ATTEMPTS_EXHAUSTED`: count 5, `attempts_exhausted`; persisted `failed_at` for mutating reserve/claim/fail; all claim/lease/completion fields NULL. Read-only status for expired pending attempt 5 has `failed_at=NULL`.
- `ALREADY_FAILED`: count and stored code; failed_at NULL only for retryable; set for terminal; claim/lease/completion fields NULL.
- `COMPLETED` / `ALREADY_COMPLETED`: count, conversation ID, both message IDs, response, completed_at set; lease/failure fields NULL.
- `LOST_CLAIM`, `CONVERSATION_BUSY`, `PAYLOAD_MISMATCH`, `NOT_FOUND`: only outcome is non-NULL.

Allowed outcomes:

| Function | Allowed outcomes |
|---|---|
| reserve | `CLAIMED`, `ALREADY_COMPLETED`, `IN_PROGRESS`, `RETRY_REQUIRED`, `CONVERSATION_BUSY`, `PAYLOAD_MISMATCH`, `FAILED_TERMINAL`, `CONVERSATION_ARCHIVED`, `ATTEMPTS_EXHAUSTED`, `NOT_FOUND` |
| claim | `CLAIMED`, `ALREADY_COMPLETED`, `IN_PROGRESS`, `CONVERSATION_BUSY`, `PAYLOAD_MISMATCH`, `FAILED_TERMINAL`, `CONVERSATION_ARCHIVED`, `ATTEMPTS_EXHAUSTED`, `NOT_FOUND` |
| renew | `RENEWED`, `LOST_CLAIM`, `ALREADY_COMPLETED`, `ALREADY_FAILED`, `NOT_FOUND` |
| status | `IN_PROGRESS`, `RECOVERY_AVAILABLE`, `FAILED_RETRYABLE`, `FAILED_TERMINAL`, `CONVERSATION_ARCHIVED`, `ATTEMPTS_EXHAUSTED`, `COMPLETED`, `NOT_FOUND` |
| fail | `FAILED_RETRYABLE`, `FAILED_TERMINAL`, `ATTEMPTS_EXHAUSTED`, `ALREADY_FAILED`, `LOST_CLAIM`, `ALREADY_COMPLETED`, `NOT_FOUND` |
| complete | `COMPLETED`, `ALREADY_COMPLETED`, `ALREADY_FAILED`, `LOST_CLAIM`, `NOT_FOUND` |

`FAILED_TERMINAL` means `generation_failed` only. Exhaustion always uses `ATTEMPTS_EXHAUSTED`. `ALREADY_COMPLETED` always returns stored completion fields. `ALREADY_FAILED` on renew/fail/complete includes stored code and timestamp in the corresponding result columns. Unknown outcomes, wrong/missing/extra columns, wrong types, malformed NULL shape, zero/multiple rows, or naive timestamps fail closed as sanitized protocol errors.

### 6. Request state-transition matrix

The reservation lifecycle must enforce the following allowed transitions. Every transition must be performed by its authorized lifecycle coordinator, with the required locks, ownership checks, and state revalidation.

#### 6.1 Allowed transitions

| Current state | Trigger or operation | Resulting state | Allowed? |
|---|---|---|---|
| No reservation | Valid new reservation | `pending` | Yes |
| No reservation | New request targets archived conversation | No reservation; `ARCHIVED_TARGET` outcome | Yes, as rejection |
| `pending` | Successful claim | `pending` with active claim metadata | Yes |
| `pending` | Successful completion | `completed` | Yes |
| `pending` | Retryable provider or processing failure | `failed_retryable` | Yes |
| `pending` | Permanent provider or processing failure | `failed_terminal` | Yes |
| `failed_retryable` | Successful reclaim | `pending` with new claim metadata | Yes |
| `failed_retryable` | Successful completion | `completed` | Yes |
| `failed_retryable` | Permanent failure or attempts exhausted | `failed_terminal` | Yes |
| `pending` | Conversation archived | `failed_terminal`, reason `conversation_archived` | Yes |
| `failed_retryable` | Conversation archived | `failed_terminal`, reason `conversation_archived` | Yes |
| `completed` | Conversation archived | `completed` | Yes; no state change |
| `failed_terminal` | Conversation archived | `failed_terminal` | Yes; no state change |
| `completed` | Duplicate request with matching identity and hash | `completed` replay | Yes; no mutation |
| `failed_terminal` | Duplicate request with matching identity and hash | Existing terminal result | Yes; no revival |
| `failed_retryable` | Duplicate request with matching identity and hash | Existing retryable result, subject to claim rules | Yes |
| `failed_terminal` | Retry or reclaim | Any nonterminal state | No |
| `completed` | Retry, reclaim, or completion overwrite | Any different state | No |

#### 6.2 Archive transition rules

The archive coordinator may transition only reservations belonging to the archived conversation that are currently `pending` or `failed_retryable`.

For each eligible reservation, the archive transaction must:

1. Persist `status = 'failed'`.
2. Persist `failure_code = 'conversation_archived'`.
3. Set `failed_at` using database time.
4. Set `updated_at` using database time.
5. Preserve `attempt_count` within the existing 1–5 database constraint and preserve the reservation's request and requested-conversation identity.
6. Clear `user_message`, `user_message_id`, `assistant_message_id`, `response_text`, `completed_conversation_id`, `completed_at`, `claim_token`, and `lease_expires_at`.
7. Delete the matching lease.
8. Commit these changes atomically with the conversation's archive timestamp.

The persisted database state is therefore a failed reservation with an archive-specific failure code. `failed_terminal` and `CONVERSATION_ARCHIVED` are public/internal representations, not database status values. The resulting row must satisfy the canonical state-shape and timestamp constraints and must not retain an associated lease.

The archive coordinator must not alter:

- Completed reservations or their stored responses.
- Reservations already terminal for another reason.
- Requests belonging to another conversation or user.

#### 6.3 Reservation rejection for archived conversations

A new request targeting an already archived conversation must be rejected with `ARCHIVED_TARGET`.

This is an operation outcome, not a stored reservation state. It must not create a reservation or lease.

The reservation coordinator must serialize against archiving and revalidate the conversation's archived state while holding the canonical conversation advisory lock.

#### 6.4 Terminal-state invariants

The following invariants are mandatory:

- `completed` is immutable with respect to request lifecycle transitions.
- `failed_terminal` cannot return to `pending` or `failed_retryable`.
- `failed_retryable` can return to `pending` only through an authorized reclaim operation.
- Archiving cannot overwrite a completed result.
- Archiving cannot replace an unrelated existing terminal reason.
- A terminalized request cannot retain an active lease or pending claim metadata.
- A completed request must retain its stored completed result for idempotent replay.
- A rejected new request targeting an archived conversation must not leave reservation or lease records.

All state transitions must be enforced by database constraints and trusted lifecycle functions where applicable, and verified through functional and independent-connection concurrency tests. Application-layer checks alone are insufficient.

## 8. Normative lock protocol — supersedes Revision 5 lock order

All **mutating lifecycle operations** use the following common ordering in a short transaction at `READ COMMITTED`. No Gemini call occurs while these locks or the transaction are held.

### 8.1 Lock order

1. **User lifecycle guard:** validate trusted writer/authenticated user; acquire the target user's row in `private.user_lifecycle_guards` with `FOR SHARE`. The row must exist. If the authenticated user or guard row is absent, return `NOT_FOUND`; never silently skip the barrier. This shared lock permits concurrent normal lifecycle operations for the same user while conflicting with account deletion's exclusive lock.
2. **Request identity advisory lock:** acquire a transaction-scoped advisory lock derived from `(user_id, request_id)`. This serializes all lifecycle mutations for the same logical request, including same UUID submitted concurrently with different conversation IDs.
3. **Non-locking reservation hint read:** read reservation without a row lock.
   - If a reservation exists, compare supplied canonical hash immediately.
   - On mismatch, return `PAYLOAD_MISMATCH` without looking up, locking, or disclosing the alternate conversation in the supplied payload.
   - If no row exists, use the submitted conversation ID as the candidate target.
4. **Conversation advisory lock:** determine the canonical conversation ID:
   - Existing pending/retryable/terminal reservation: its stored requested conversation ID.
   - Existing completed reservation: its stored completed conversation ID, including a conversation created from an originally NULL request.
   - No reservation: the submitted conversation ID, if non-NULL.
   Acquire the transaction-scoped conversation advisory lock when the canonical conversation ID is non-NULL.
5. **Separate READ COMMITTED command and re-read:** after advisory locks are acquired, issue a separate SQL command to re-read the reservation without a row lock. This obtains a fresh READ COMMITTED statement snapshot. Revalidate existence, hash, canonical conversation, and state.
6. **Conversation row validation/lock:** if the request is not an already-completed replay, validate and lock the conversation row before any reservation/lease/message write that can invoke an immediate conversation FK. Reject missing or archived conversation without creating or mutating reservation state.
7. **Reservation row:** lock/re-read or insert the reservation row. Revalidate state, hash, and claim token under the row lock.
8. **Lease row:** lock/insert/update/delete lease only after reservation row lock. Never overwrite a competing request's token. Resolve unique conflicts by re-reading the winner and returning the appropriate busy/replay outcome.
9. **Messages/completion:** insert messages and update completion only after the prior locks and validations. Completion, reservation update, and lease deletion are atomic.
10. Commit. Release all transaction-scoped locks before invoking Gemini.

**Important:** The request-identity advisory lock comes before conversation advisory lock. This resolves the same-request/same-UUID/different-conversation race: only one caller can decide the canonical conversation and proceed. Do not acquire a conversation lock based solely on an unverified alternate conversation supplied alongside an existing request ID.
### 8.1.1 Deterministic advisory-lock key derivation

All request-identity and conversation-identity advisory locks must use one deterministic, versioned, domain-separated key derivation algorithm.

The database and backend implementations must produce identical keys for identical inputs. They must not independently invent, truncate, hash, or serialize lock identifiers.

#### 1. Request-identity lock input

Construct the request-lock input as the exact concatenation of:

1. ASCII bytes of `PRANEXA:C2.5C:LOCK:V1:REQUEST`
2. The 16 UUID bytes of `user_id`.
3. The 16 UUID bytes of `request_id`.

The UUID bytes must use the standard 16-byte network-order representation. Do not use UUID text formatting, hyphens, locale-dependent encoding, or platform-specific memory layout.

#### 2. Conversation-identity lock input

Construct the conversation-lock input as the exact concatenation of:

1. ASCII bytes of `PRANEXA:C2.5C:LOCK:V1:CONVERSATION`
2. The 16 UUID bytes of `user_id`.
3. The 16 UUID bytes of `conversation_id`.

Use the same UUID byte representation and concatenation rules as the request-lock input.

#### 3. SHA-256 and PostgreSQL key conversion

For either lock type:

1. Calculate SHA-256 over the complete input byte sequence.
2. Read digest bytes 0–3 as one unsigned 32-bit big-endian integer.
3. Read digest bytes 4–7 as a second unsigned 32-bit big-endian integer.
4. Convert each unsigned value to a signed 32-bit integer using two's-complement interpretation:
   - If the unsigned value is less than `2^31`, retain its value.
   - Otherwise, subtract `2^32`.
5. Pass the resulting two signed integers, in the same order, to PostgreSQL's two-integer transaction-scoped advisory-lock functions.

Use the appropriate transaction-scoped shared or exclusive lock mode required by the operation. Do not substitute session-scoped advisory locks.

#### 4. Domain separation and versioning

The request and conversation prefixes must remain different. The `V1` component identifies this exact encoding and derivation protocol.

- Request locks must use only the `REQUEST` domain.
- Conversation locks must use only the `CONVERSATION` domain.
- User identity must always be included in the hash input.
- Never reuse a lock domain for a different identity type.
- Any future change to prefixes, encoding, digest selection, byte offsets, or integer conversion requires a separately versioned lock protocol and a coordinated migration plan.

#### 5. Collision and correctness requirements

The derived advisory-lock key is a coordination mechanism, not a database identity or uniqueness guarantee.

A SHA-256 truncation collision may cause unrelated operations to serialize unnecessarily. It must never be treated as proof that two request IDs or conversation IDs are equal.

Database primary keys, unique constraints, ownership checks, and canonical identity comparisons remain authoritative.

Every lifecycle coordinator must use the same derivation implementation for the relevant identity. The backend must not independently generate a different key from a textual UUID, and database functions must not use a different hash or byte order.

#### 6. Verification requirements

Before enabling lifecycle operations, verify that:

- The database and backend produce identical digest inputs for known test UUIDs.
- Both implementations produce identical SHA-256 digests.
- Both implementations produce identical signed integer pairs.
- Changing the user UUID changes the input.
- Changing the request or conversation UUID changes the input.
- Request and conversation domains produce different input prefixes.
- Negative signed integer values are handled correctly.
- Lock acquisition uses the expected two-integer PostgreSQL advisory-lock functions.

Include fixed test vectors containing the input bytes, SHA-256 digest, and final signed integer pair. These vectors must be independently checked by the database and backend test suites.
### 8.2 Completed replay exception

After acquiring the shared user guard and request identity lock, read and hash-check the reservation. Determine and acquire the canonical conversation advisory lock for the stored completed conversation if one exists. Re-read in a separate READ COMMITTED command. If completed, return the persisted completion immediately, even if the conversation is archived; do not lock the conversation row or reject based on archive state.

This ordering allows a completed replay to coordinate with archive without changing the completed result. Archive takes the conversation advisory lock but never the request advisory lock. If archive owns the conversation lock first, replay waits, then re-reads and returns completed. If replay owns it first, replay returns and archive proceeds.

### 8.3 Completion when `conversation_id` is NULL

When a claimed request has no existing conversation, completion must create a new conversation without violating the canonical advisory-lock-before-row-lock ordering.

The completion coordinator must perform the following steps inside one short, top-level `READ COMMITTED` transaction:

1. Verify the trusted backend execution context and derive the user identity from the authenticated context.
2. Acquire the shared user lifecycle guard using `FOR SHARE`. Require the guard to exist and `lifecycle_state='active'`; otherwise fail closed.
3. Acquire the request-identity transaction advisory lock using the canonical, versioned, user-scoped key derivation.
4. Read the reservation without taking a row lock. Confirm that it belongs to the user and is eligible for completion. If it is already completed, return the stored completed result without creating another conversation or inserting duplicate messages. If it is terminal or otherwise ineligible, return the corresponding safe terminal outcome.
5. Generate a candidate conversation UUID using the database UUID generator. Do not derive the candidate from user-controlled input.
6. Acquire the transaction-scoped conversation advisory lock for `(user_id, candidate_conversation_id)` using the canonical conversation-key derivation.
7. Check whether that candidate conversation UUID already exists. If it exists, discard the candidate and generate another candidate. Do not lock the reservation or lease rows before obtaining a non-conflicting candidate.
8. Retry candidate generation and the conversation advisory-lock/check sequence no more than three times in total.
9. Once a non-conflicting candidate is found, lock the reservation row and then its lease row, preserving the canonical row-lock order.
10. Revalidate the reservation after obtaining its row lock. Require the expected user, request identity and hash, `conversation_id IS NULL`, `status='pending'`, the expected claim token, and a valid unexpired lease. Do not rely on the earlier non-locking read as proof that the claim remains valid.
11. Recheck the candidate conversation identity and all applicable ownership and uniqueness constraints before inserting.
12. Atomically create the conversation using the candidate UUID, insert the associated user and assistant messages, associate the reservation with the new conversation, mark the reservation completed, store the completed response and completion metadata, and delete the matching lease.
13. Commit all changes together.

If the reservation is no longer eligible when revalidated, do not create a conversation or insert messages. Return the appropriate safe outcome and leave the transaction without partial completion effects.

If all three candidate UUIDs conflict, roll back the transaction and return a sanitized retryable internal error. Do not fall back to locking the reservation first, bypass the advisory lock, or create a conversation using an unchecked UUID. The caller may retry the same logical request using the same request UUID and request hash.

A candidate UUID collision is distinct from an advisory-lock hash collision. Advisory-lock hash collisions may cause additional serialization but must never be treated as proof that two conversation UUIDs are equal. Database primary-key and uniqueness constraints remain authoritative.

The transaction must not call Gemini or any other external provider. Provider invocation is permitted only after the backend has independently confirmed that the claim transaction committed successfully. If commit acknowledgement is lost, the outcome is unknown: do not invoke the provider until the same request UUID and hash have been reconciled through the lifecycle protocol.

All conversation creation, message insertion, reservation completion, and lease deletion must be atomic. No partial conversation or message records may remain after a failed completion.
### 8.4 Status reads

`get_chat_request_status` remains one read-only MVCC query and does not acquire advisory locks. It returns a consistent statement snapshot, but it may observe a state immediately before or after a concurrent archive/deletion transaction. This is an accepted property; status must not mutate or reveal token/pending payload/hash.

### 8.5 Cleanup lock participation

Cleanup candidate discovery must be non-locking. It may identify eligible reservation keys, but must not acquire reservation row locks or use `FOR UPDATE SKIP LOCKED` during discovery.

**Exactly one candidate may be processed per cleanup transaction.** A cleanup transaction must not process, reserve, or retain row locks for multiple candidates.

For each candidate:

1. Begin a short top-level `READ COMMITTED` transaction.
2. Acquire the candidate user's shared lifecycle guard using `FOR SHARE`. If the guard is missing or the user is no longer valid, skip the candidate without creating a guard.
3. Acquire the request-identity transaction-scoped advisory lock derived from `(user_id, request_id)`.
4. Perform a non-locking reservation hint read. Determine the canonical conversation ID:
   - For a completed reservation, use its stored completed conversation ID.
   - For any other reservation with a conversation association, use its stored requested conversation ID.
   - If no conversation is associated, no conversation advisory lock is required.
5. Acquire the canonical conversation advisory lock when the conversation ID is non-NULL.
6. Issue a separate SQL command to re-read the reservation under a fresh `READ COMMITTED` statement snapshot.
7. Revalidate that the reservation still exists, belongs to the candidate user, and remains eligible for cleanup. If it has changed or disappeared, do not delete it.
8. When required by the deployed FK and coordinator design, lock the conversation row before locking the reservation row.
9. Lock the reservation row, then its matching lease row, in that order.
10. Revalidate retention age, state, ownership, and lease consistency under the acquired locks.
11. Delete only the eligible reservation metadata and its matching lease metadata. Commit before processing another candidate.

The cleanup transaction must never lock a reservation row before acquiring the required request and conversation advisory locks. It must never acquire a new advisory lock after taking a reservation or lease row lock.

If a candidate cannot be processed safely, roll back that candidate's transaction and continue only with a new independent candidate transaction. Cleanup must be retry-safe and must not alter conversation or message history.

No batch may retain locks across candidates. No alternative multi-candidate transaction or reservation-first `SKIP LOCKED` strategy is permitted.

### 8.6 Archive and conversation hard-deletion policy

#### A. Archive coordinator

Archiving is a logical lifecycle operation handled by a dedicated trusted coordinator. It is not implemented by directly updating the conversation from the browser or through an uncoordinated API route.

The coordinator contract is:

`private.archive_conversation(p_user_id uuid, p_conversation_id uuid)`

It returns exactly:

`outcome text, archived_at timestamptz, terminalized_request_count integer`

Allowed outcomes:

- `ARCHIVED`: the conversation was newly archived.
- `ALREADY_ARCHIVED`: the conversation was already archived. Return its original `archived_at` value and `terminalized_request_count=0`.
- `NOT_FOUND`: the conversation does not exist or does not belong to the authenticated user. Do not disclose whether another user's conversation exists.

The archive coordinator must execute in one short, top-level `READ COMMITTED` transaction and follow this exact lock order:

1. Verify trusted writer identity and derive the user identity from the authenticated context.
2. Acquire the user's shared lifecycle guard using `FOR SHARE`. Require the guard to exist and `lifecycle_state='active'`; otherwise fail closed.
3. Acquire the transaction-scoped conversation advisory lock derived from `(user_id, conversation_id)`.
4. Lock and validate the owned conversation row.
5. If already archived, return `ALREADY_ARCHIVED` with the original archive timestamp and count zero. Do not change the original timestamp.
6. Identify pending and retryable-failed reservations associated with this conversation.
7. Lock the affected reservation rows in deterministic ascending `request_id` order. Do not acquire request-identity advisory locks after acquiring the conversation advisory lock.
8. Lock the corresponding lease rows only after their reservation rows, using deterministic ordering.
9. Revalidate the affected reservation states and associations.
10. Set the conversation's `archived_at` using database time.
11. Transition only pending and retryable-failed reservations targeting this conversation to the terminal `conversation_archived` state. Set `failed_at` using database time; clear pending message, claim token, and lease-expiry fields.
12. Delete the corresponding lease rows.
13. Commit the conversation archive, reservation terminalization, and lease invalidation atomically.

The coordinator must not change completed reservations, terminal `generation_failed` reservations, or terminal `attempts_exhausted` reservations.

If any part fails, the entire archive transaction must roll back. It must not leave an archived conversation with active associated claims, or terminalized reservations while the conversation remains unarchived.

The archive coordinator must not acquire request-identity advisory locks after acquiring the conversation advisory lock. Ordinary lifecycle operations acquire request identity before conversation identity; adding request locks here would invert that ordering.

The archive coordinator is separate from the six chat lifecycle RPCs. Its ownership, `EXECUTE` allowlist, fixed safe `search_path`, trusted identity checks, and effective privileges require the same security review as those RPCs.

#### B. Conversation hard deletion — deferred

Conversation hard deletion is **not part of this implementation phase**.

- Archive is the only supported normal user-facing conversation removal operation.
- Do not implement a conversation hard-delete RPC, trigger-based deletion coordinator, scheduled conversation purge, or direct browser/API DELETE path in this phase.
- Do not delete conversations or messages through routine reservation cleanup.
- Preserve the existing FK behavior until a separately reviewed retention and purge design establishes the required changes.
- Do not add a `BEFORE DELETE` trigger that waits for a conversation advisory lock after the conversation row has already been locked. That can create a lock cycle with lifecycle operations holding the advisory lock while waiting for the conversation row.

Any future hard-deletion work requires a separate approved design specifying the retention threshold, archive prerequisites, replay-history consequences, reservation and lease cleanup, FK behavior, lock order, privilege model, operational recovery, and independent-connection concurrency tests.

Until that separate design passes review, conversation hard deletion remains disabled and must not be treated as an implementation requirement for this revision.

### 8.7 Locking assumptions that must be tested

The advisory protocol does not erase PostgreSQL row locks, FK key-share locks, unique-index waits, cascade/restrict behavior, trigger execution, or commit-time checks. The deployed schema and all writers must be inspected. Explicitly locking the conversation row before child writes is intended to order immediate FK protections, but is not a substitute for verifying every deployed FK, trigger, and writer.

## 9. Account deletion and conversation hard deletion

### 9.1 User lifecycle guard provisioning

The system must maintain exactly one lifecycle guard row for every registered Supabase Auth user. Lifecycle RPCs must fail closed if the required guard row is missing or its state is not eligible for the requested operation.

#### 9.1.1 Guard table

Create the private table `private.user_lifecycle_guards` with the following logical schema:

- `user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE`
- `lifecycle_state text NOT NULL`
- `deletion_started_at timestamptz NULL`

Enforce these constraints:

- `lifecycle_state` must be either `active` or `deleting`.
- An `active` row must have `deletion_started_at IS NULL`.
- A `deleting` row must have `deletion_started_at IS NOT NULL`.
- Each Auth user must have at most one guard row, enforced by the primary key.

New users must receive an `active` guard row with a NULL `deletion_started_at`. The guard row must be created as part of the registration transaction, not through an asynchronous process.

#### 9.1.2 Registration trigger and provisioning barrier

Install a trusted database registration trigger on `auth.users` that creates the corresponding lifecycle guard row in the same transaction as user registration.

Before inserting the guard row, the trigger must acquire a transaction-scoped shared advisory lock using one fixed, documented provisioning-barrier key. Every registration trigger invocation must use the same key.

The initial trigger installation and backfill must be performed through a controlled migration procedure:

1. Install the registration trigger while holding the required database DDL lock on `auth.users`. Ensure that registration transactions already in progress have completed before the trigger installation commits.
2. Do not enable normal lifecycle RPC execution until the trigger installation and initial backfill have both been verified.
3. In a separate top-level transaction, acquire the transaction-scoped exclusive advisory lock using the same provisioning-barrier key.
4. While holding the exclusive lock, perform an idempotent backfill of missing guard rows for existing `auth.users` records. Insert only missing rows and initialize them as `active` with `deletion_started_at = NULL`.
5. Verify that every existing Auth user has exactly one corresponding guard row and that no invalid lifecycle state or timestamp combination exists.
6. Commit the backfill transaction before declaring provisioning complete.

The registration trigger's shared lock and the backfill's exclusive lock form a provisioning barrier. The exclusive lock waits for registration transactions that have acquired the shared lock and prevents new trigger executions from passing the barrier until the backfill commits. Registrations that proceed afterward must create their guard rows through the trigger in their own registration transaction.

Do not perform the backfill before the registration trigger is safely installed. Do not enable lifecycle RPCs during an incomplete installation or backfill. If installation, backfill, or verification fails, keep lifecycle RPCs disabled until the provisioning procedure has been safely completed.

#### 9.1.3 Lifecycle operation requirements

All normal user-scoped lifecycle operations, including reservation, claim, completion, failure handling, archive, and cleanup, must:

- Acquire the user's lifecycle guard using the shared row lock `FOR SHARE` before acquiring request or conversation advisory locks.
- Require the guard row to exist.
- Require `lifecycle_state = 'active'`.
- Fail closed if the guard is absent, malformed, or in the `deleting` state.
- Keep the shared guard lock until the lifecycle transaction commits or rolls back.

Account deletion must acquire the same guard row using `FOR UPDATE`, set `lifecycle_state = 'deleting'`, and set `deletion_started_at` in its Phase A transaction, as specified in Section 9.2. This exclusive row lock prevents normal lifecycle operations from passing the guard while deletion is being initiated.

#### 9.1.4 Privileges and integrity

The guard table and registration trigger must be inaccessible to untrusted clients. Only the trusted registration mechanism and explicitly authorized lifecycle coordinators may create or modify guard rows.

Revoke direct client privileges on the guard table, including privileges inherited through `PUBLIC` or other roles. Review effective privileges, role memberships, ownership, schema access, trigger-function execution, and any `SECURITY DEFINER` function configuration.

The registration trigger must use a fixed, trusted search path, schema-qualified object references, and a restricted execution owner. It must not accept a client-supplied lifecycle state or deletion timestamp.

Verify the foreign key cascade behavior during Auth user deletion and ensure it is consistent with the two-phase account-deletion protocol in Section 9.2.

Provisioning is not considered complete until trigger installation, backfill, guard-row coverage, lifecycle-state constraints, and effective privilege checks have all passed.

### 9.2 Coordinated account deletion — two-phase guarded protocol

Account deletion uses a trusted backend coordinator and the private user lifecycle guard. It is a two-phase protocol, not one transaction spanning PostgreSQL and the Supabase Auth administrative API.

The guard row must contain:

- `user_id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE`
- `lifecycle_state`, restricted to `active` or `deleting`
- `deletion_started_at timestamptz`, NULL while active and set when deletion begins

All normal lifecycle, archive, and cleanup operations must acquire the user's shared guard lock and verify that `lifecycle_state='active'`. A user whose guard is `deleting` must not start or continue a new lifecycle mutation. Missing guard rows fail closed.

#### Phase A — Mark deleting and purge lifecycle metadata

The trusted deletion coordinator performs the following in one short, top-level `READ COMMITTED` transaction:

1. Identify the user from the trusted authenticated account-deletion context. Never accept an arbitrary user ID from an untrusted client as authorization.
2. Lock the user's guard row using `SELECT ... FOR UPDATE`.
3. If no guard row exists, fail closed and report a sanitized deletion-coordination error. Do not create a replacement guard.
4. If the guard is already `deleting`, treat the operation as a resumable deletion and continue only through the explicitly authorized recovery path.
5. If the guard is `active`, update it to `lifecycle_state='deleting'` and set `deletion_started_at` using database time.
6. Delete that user's private reservation rows. Their dependent lease rows must be removed through the verified reservation-to-lease cascade or an explicitly coordinated equivalent.
7. Verify that no reservation or lease metadata for the user remains.
8. Commit the transaction.

The exclusive guard lock waits for compliant operations holding shared locks to finish. Once Phase A commits, subsequent lifecycle, archive, and cleanup operations must observe `deleting` and refuse new mutations. Do not acquire request or conversation advisory locks after taking the exclusive guard.

#### Phase B — Delete the Supabase Auth user

Only after Phase A has committed may the trusted backend coordinator invoke the authorized Supabase Auth administrative deletion operation for that same user.

- Do not expose the administrative deletion credential or operation to the browser.
- Do not directly delete or broadly update `auth.users` through an application-facing SQL function.
- The verified Auth deletion process is expected to remove the user's guard row and the user's conversations and messages through their configured foreign-key cascades.
- Do not assume those cascades, triggers, or their ordering are correct until they have been verified against the actual Supabase environment.
- Confirm deletion using a trusted administrative verification path. Do not infer successful deletion merely from an HTTP response whose outcome is ambiguous.

#### Failure and recovery behavior

- If Phase A fails before commit, its transaction must roll back. The account remains in its prior state.
- If Phase A commits but Phase B fails, times out, or has an ambiguous result, leave the guard in `deleting`. Do not automatically reactivate the account.
- A trusted recovery operation must determine whether the Auth user still exists. If it exists, retry the authorized Auth deletion for the same user. If it no longer exists, verify that the expected cascades and cleanup completed.
- Recovery must be idempotent. It must not recreate the guard, restore deleted reservations, or expose the account to new lifecycle operations.
- If Auth deletion or cascade verification fails, retain the deletion-in-progress condition and raise a sanitized operational alert for investigation.
- Never allow a browser, legacy API route, or uncoordinated administrative path to bypass this protocol.

#### Required verification before approval

This protocol remains implementation-pending until tested in a disposable local environment and a non-production hosted Supabase environment. Tests must establish:

- The actual Auth deletion transaction and trigger execution behavior.
- Guard-row lock privileges and ownership.
- The registration, lifecycle, and deletion race behavior.
- The exact FK cascade/restrict ordering for reservations, leases, conversations, messages, and guard rows.
- Safe recovery after Phase A succeeds but Auth deletion fails or has an ambiguous outcome.
- No deadlocks, partial lifecycle metadata, orphaned rows, or surviving user-owned data after successful deletion.

The two phases provide a durable deletion barrier and recoverable coordination. They do not make the PostgreSQL transaction and the external Auth administrative operation one atomic transaction.
### 9.3 Conversation hard deletion — deferred

Conversation hard deletion is explicitly outside the implementation scope of Revision 6.

The supported user-facing operation for removing a conversation from normal use is the archive operation defined in Section 8.6. Archiving must preserve the conversation and its message history.

The cleanup process defined in Sections 8.5 and 10 is limited to eligible reservation and matching lease metadata. It must never delete conversation rows or message history.

Revision 6 must not introduce or enable:

- A conversation hard-delete RPC or coordinator.
- A scheduled conversation purge or retention worker.
- A `BEFORE DELETE` trigger that coordinates conversation deletion.
- Direct client or backend deletion of conversation or message rows.
- Any automatic hard-delete behavior triggered by archiving, reservation cleanup, or lease expiration.

Existing foreign-key behavior must be preserved unless a separate, explicitly approved schema revision authorizes a change. Do not introduce cascading conversation or message deletion as part of this revision.

A future hard-deletion design requires a separate approved contract defining, at minimum:

1. The retention threshold and eligible conversation states.
2. The authorization and trusted execution boundary.
3. A deadlock-safe lock order covering lifecycle guards, request identities, conversation identities, and affected rows.
4. Foreign-key behavior and the exact deletion scope.
5. Replay, concurrency, retry, and recovery behavior.
6. Privilege restrictions and independent verification tests.

Until that separate contract is approved and implemented, conversation hard deletion remains disabled and is not a Revision 6 release requirement.

## 10. Cleanup and retention

Cleanup is a privileged maintenance operation, separate from user-facing lifecycle calls. It must participate in the same lifecycle coordination protocol and must not bypass archive or account-deletion barriers.

### 10.1 Candidate discovery and transaction scope

- Candidate discovery must be read-only and non-locking. It identifies potentially eligible reservation keys without acquiring reservation row locks.
- **Exactly one candidate may be processed per cleanup transaction.**
- Each candidate must be processed in its own short, top-level `READ COMMITTED` transaction.
- A transaction must not process multiple candidates, retain locks across candidates, or use reservation-first `FOR UPDATE SKIP LOCKED`.
- Candidate discovery is advisory only. Eligibility must be rechecked after the required locks are acquired.

### 10.2 Required lock and deletion sequence

For each candidate, cleanup must follow this exact sequence:

1. Acquire the user's shared lifecycle guard using `FOR SHARE`. If the guard is missing or the user is no longer valid, do not create a guard or proceed with deletion.
2. Acquire the request-identity transaction-scoped advisory lock derived from `(user_id, request_id)`.
3. Perform a non-locking reservation hint read and determine its canonical conversation ID.
4. If the canonical conversation ID is non-NULL, acquire its transaction-scoped conversation advisory lock.
5. Issue a separate SQL command to re-read the reservation using a fresh `READ COMMITTED` statement snapshot.
6. Revalidate the reservation's existence, ownership, state, and retention eligibility.
7. When required by the deployed FK and coordinator design, lock the conversation row.
8. Lock the reservation row, followed by its matching lease row.
9. Revalidate all deletion conditions under the acquired locks.
10. Delete only eligible reservation metadata and its matching lease metadata. Commit before processing another candidate.

Never lock a reservation or lease row before acquiring the required advisory locks. Never acquire a new advisory lock after taking a reservation or lease row lock.

If the reservation has disappeared, changed state, become ineligible, or cannot be safely coordinated, do not delete it. Roll back the candidate transaction when necessary and process any subsequent candidate in a separate transaction.

### 10.3 Retention eligibility

Cleanup may delete only:

- Completed reservations older than 30 days, measured from their persisted completion timestamp.
- Terminal failed reservations older than 7 days, measured from their persisted terminal failure timestamp.

Cleanup must exclude:

- Pending reservations.
- Retryable-failed reservations.
- Reservations whose state or timestamps violate the defined state invariants.
- Reservations currently involved in an unresolved lifecycle operation.
- Any candidate whose ownership, canonical conversation association, or retention eligibility cannot be verified.

The retention thresholds are strict: a reservation becomes eligible only after it is older than the applicable threshold.

### 10.4 Deletion scope and consistency

- Delete only private reservation metadata and its matching lease metadata.
- Never delete conversations or messages as part of routine cleanup.
- Never use cleanup as a substitute for conversation archive, conversation hard deletion, or account deletion.
- Do not remove a lease belonging to a different request or a newer claim.
- If an inconsistent terminal reservation has a surviving lease, repair or remove that lease only after acquiring the required user guard and advisory locks, then locking the conversation (when required), reservation, and lease in the prescribed order.
- If the inconsistency cannot be resolved safely, leave the records unchanged and report a sanitized maintenance error for investigation.
- All cleanup changes for a candidate must commit atomically. A failed transaction must not leave partial deletion.

### 10.5 Cleanup executor privileges

- The cleanup LOGIN executor must not have direct table `DELETE` or other unintended direct DML privileges.
- It may execute only the explicitly allowlisted, constrained cleanup function owned by a restricted `NOLOGIN` role.
- Verify effective privileges, including PUBLIC grants, inherited role memberships, ownership, schema `CREATE`, `SELECT`, `INSERT`, `UPDATE`, `DELETE`, `TRUNCATE`, `REFERENCES`, `TRIGGER`, and function `EXECUTE`.
- The cleanup function must use a fixed safe `search_path`, schema-qualified object references, trusted executor validation, and the exact one-candidate transaction protocol defined above.
- No cleanup path may bypass the user lifecycle guard or the request/conversation advisory lock protocol.

## 11. C1 compatibility and forward migration requirements

C1 source: `supabase/migrations/20261104194500_create_chat_request_reservations.sql`.

Known C1 contract:
- Reservation PK `(user_id, request_id)`.
- Auth-user FK CASCADE.
- Requested/completed conversation FKs RESTRICT.
- Message-ID FKs RESTRICT.
- Attempt count 1–5.
- Pending shape requires message/token/expiry.
- Failed/completed shapes clear pending fields.
- Response <=100,000 characters.
- No `failed_at`.
- Forced RLS with no API grant/policy.
- Base conversations: `id` primary key, `user_id` FK to `auth.users` CASCADE.
- Base messages: `id` primary key, `conversation_id` FK to conversations CASCADE.
- Authenticated message INSERT is granted under ownership RLS in the existing schema.

Forward migration must catalog-check and add/ensure:
- `failed_at`.
- State/timestamp constraints distinguishing retryable and terminal failures.
- Preserve 100,000-character response bound and add 400,000-byte bound.
- Unique `(conversations.id, user_id)`.
- Unique reservation `(user_id, request_id, requested_conversation_id)` where needed by the intended ownership FK design.
- Unique `(messages.id, conversation_id)`.
- Composite ownership FKs for reservation conversation references.
- Composite message/conversation FKs for completion message IDs.
- Lease table: `conversation_id` primary key; unique `(user_id, request_id)`; reservation FK with lease cascade; conversation ownership FK RESTRICT.
- Supporting FK/retention indexes.
- Trusted-function synchronization of reservation token/expiry mirrors with lease row.
- `archived_at` and archive-state constraints/behavior.
- Revoke authenticated direct message INSERT only when trusted completion is ready and cutover is coordinated; preserve authenticated reads and ownership behavior.

Preflight must verify complete definitions, not just names or partial predicates:
- Ordered columns and key order.
- FK source/target columns, actions, match type, deferrability, validation state.
- Unique constraints and backing indexes.
- Index table, access method, key/include columns, predicate, expressions, validity/readiness.
- Triggers, enabled state, function owner, security mode, and search path.
- Table/column grants, PUBLIC grants, effective role memberships, ownership, schema CREATE, and all relevant privilege bits.
- RLS enabled/forced state and policies.
- Existing extension/schema placement and execute privileges.

Do not assume any key, index, constraint, role, extension, or grant exists without catalog evidence. Do not execute the migration as part of a documentation review.

### Backend lifecycle orchestration and provider invocation

The backend is responsible for coordinating lifecycle RPCs and external provider execution. PostgreSQL remains the authoritative source of truth for reservation state, claim ownership, completion, failure, and idempotent replay.

#### 1. Request orchestration

For each incoming chat request, the backend must:

1. Authenticate the caller and derive the user identity from the trusted authentication context.
2. Validate and normalize the request payload according to the API contract.
3. Calculate the canonical request hash using the contract-defined hashing rules.
4. Preserve the original request UUID and request hash throughout retries and reconciliation.
5. Invoke the reservation lifecycle operation.
6. Handle the returned outcome explicitly. Do not infer database state from HTTP status or error text alone.
7. Invoke the claim lifecycle operation only when the reservation outcome permits claiming.
8. Confirm that the claim transaction committed and returned the expected claimed state and claim metadata.
9. Invoke Gemini only after successful claim confirmation and outside any database transaction.
10. Submit the provider result through the authorized completion lifecycle operation.
11. If provider execution or completion fails, use the authorized failure and reconciliation protocol without bypassing reservation state or claim-token validation.

#### 2. Provider invocation conditions

Gemini may be invoked only when all of the following conditions are satisfied:

- The original request has a valid reservation.
- The backend has received and verified a committed claim result.
- The request is in the expected claimed state.
- The claim metadata is valid and belongs to the current claim attempt.
- The request has not been completed or terminalized.
- The backend is not handling an ambiguous database commit outcome.

Provider invocation must occur outside PostgreSQL transactions. No lifecycle row locks or transaction-scoped advisory locks may be held open while waiting for Gemini.

#### 3. Outcomes that prohibit provider invocation

The backend must not invoke Gemini when the reservation or reconciliation operation establishes any of the following:

- `ARCHIVED_TARGET`
- `completed`
- `CONVERSATION_ARCHIVED`
- `failed_terminal`
- An invalid or expired claim
- A claim owned by another attempt
- A request whose canonical state cannot be established safely

For a matching completed request, return the stored completed response. For an existing request terminalized by archive, return the stored terminal state. For a new request targeting an archived conversation, return the `ARCHIVED_TARGET` rejection defined in Sections 5, 7, and 12.

#### 4. Ambiguous database outcomes

If a claim, completion, or failure RPC has an ambiguous outcome because of a lost connection, timeout, or lost commit acknowledgement:

- Treat the database outcome as unknown.
- Do not assume rollback or commit.
- Do not invoke Gemini based only on the original RPC request having been sent.
- Reconcile using the same user identity, request UUID, and request hash.
- Use only the canonical lifecycle RPCs to establish the current state.
- Do not generate a replacement request UUID or create a second logical request.
- If the canonical state remains uncertain, return a sanitized retryable or indeterminate API result.

An ambiguous completion result must never cause a second provider invocation merely because the backend did not receive the completion acknowledgement.

#### 5. Provider failure and retry handling

Provider errors, timeouts, and ambiguous provider responses must be mapped through the contract-defined failure policy.

The backend must not directly modify reservation status, claim metadata, lease rows, or terminal reasons. It must use the authorized failure lifecycle operation.

Before any provider retry, the backend must establish that the request remains eligible and that a new valid claim has been committed. It must not reuse an expired or superseded claim token.

A provider timeout must not be treated as proof that Gemini did not process the request. Any retry must follow the explicit retry and idempotency policy.

#### 6. Response consistency

The backend must preserve the distinctions between:

- A new request rejected with `ARCHIVED_TARGET`.
- An existing request terminalized with `CONVERSATION_ARCHIVED`.
- A matching completed request replayed with its stored result.
- A retryable request that remains eligible for a later claim.

Use the exact HTTP status, response schema, and error mapping defined by the API contract. Do not convert a terminal result into a successful provider execution or a new reservation.

#### 7. Integration verification

Backend integration tests must verify:

- Gemini is invoked only after a confirmed committed claim.
- Gemini is never invoked for completed, terminal, archived-target, or uncertain requests.
- A lost claim commit acknowledgement triggers reconciliation rather than provider invocation.
- A lost completion acknowledgement does not trigger duplicate provider execution.
- Retries preserve the original request UUID and request hash.
- Claim tokens are checked and superseded tokens cannot complete or fail a request.
- Provider calls happen outside database transactions.
- API responses match the canonical reservation and archive outcomes.

### Failure handling and recovery

The backend must distinguish database transaction failures from external provider failures. An uncertain database commit and an uncertain Gemini response require different recovery procedures.

#### 1. Database transaction failure

When a lifecycle RPC reports a confirmed transaction failure or rollback:

- Treat the operation as unsuccessful.
- Do not assume that any mutation from the failed transaction was committed.
- Retry only through the authorized lifecycle protocol.
- Preserve the original user identity, request UUID, and request hash.
- Do not bypass advisory locks, row locks, ownership checks, or state-transition rules.

A confirmed rollback may be retried when the operation remains eligible under the canonical database state.

#### 2. Ambiguous database commit outcome

When the backend loses its connection, times out, or loses the commit acknowledgement while a transaction may have committed, classify the result as `UNKNOWN`.

The backend must:

1. Stop the current execution path.
2. Avoid assuming either commit or rollback.
3. Avoid invoking Gemini if the uncertain operation is the claim transaction.
4. Reconcile the original request through the authorized lifecycle RPCs.
5. Use the same user identity, request UUID, and request hash.
6. Follow the canonical state returned by the database after reconciliation.
7. Return a sanitized retryable or indeterminate result if the state cannot be established safely.

Do not generate a replacement request UUID, create a duplicate logical reservation, or manually modify database records to resolve uncertainty.

#### 3. Gemini provider failure

Gemini execution occurs outside the PostgreSQL transaction.

When Gemini returns a confirmed failure:

- Submit the failure through the authorized failure lifecycle RPC.
- Let the database determine whether the request remains retryable or becomes terminal.
- Preserve the original request UUID and request hash.
- Do not directly update reservation or lease records from the backend.

A provider failure must not automatically be interpreted as a database transaction failure.

#### 4. Ambiguous Gemini response

If Gemini times out, the connection is lost, or the provider response is otherwise ambiguous, the backend must not assume that Gemini did not process the request.

The backend must:

- Treat the provider outcome as uncertain.
- Follow the documented provider retry and failure policy.
- Use the current claim token only while it remains valid and authorized.
- Reconcile the reservation through the lifecycle protocol before attempting another provider execution.
- Obtain a new committed claim before any permitted retry.
- Never submit a result using an expired or superseded claim token.

Do not claim exactly-once provider execution. PostgreSQL transaction atomicity does not make an external Gemini call atomic or guarantee that an ambiguous provider request was executed only once.

#### 5. Completion acknowledgement failure

If the completion RPC may have committed but its acknowledgement is lost:

- Treat completion as unknown.
- Do not invoke Gemini again merely because the completion response was not received.
- Reconcile using the original request UUID and request hash.
- If the reservation is completed, return the stored completed response.
- If it is terminal, return the stored terminal result.
- If it remains eligible for retry, follow the documented claim and retry protocol.
- If the canonical state cannot be established, return a sanitized indeterminate result.

A completed reservation must never be overwritten by a later provider response.

#### 6. Archive and terminal recovery

If an existing request was terminalized by archiving:

- Preserve `failed_terminal` and the terminal reason `conversation_archived`.
- Do not recreate its lease.
- Do not reclaim or invoke Gemini for that request.
- Return the existing terminal result using the API mapping defined in Sections 5, 7, and 12.

A new request targeting an archived conversation must be rejected with `ARCHIVED_TARGET` and must not create reservation or lease records.

#### 7. Observability and security

Logs and metrics must distinguish at least:

- Confirmed database rollback.
- Ambiguous database commit.
- Confirmed provider failure.
- Ambiguous provider response.
- Claim expiration or supersession.
- Completion acknowledgement loss.
- Terminal request retrieval.
- Archive-related request rejection.

Do not log authentication tokens, provider secrets, claim tokens, raw sensitive prompts, or database connection credentials.

Error responses must be sanitized and must not expose SQL details, internal lock keys, stack traces, or cross-user resource existence.

#### 8. Recovery verification

Tests must simulate:

- Confirmed transaction rollback.
- Lost claim commit acknowledgement.
- Lost completion commit acknowledgement.
- Confirmed Gemini failure.
- Gemini timeout after the provider may have processed the request.
- Expired and superseded claim tokens.
- Completed-result reconciliation.
- Terminal-result reconciliation.
- Archive racing with reservation and claim operations.

The expected behavior must be verified using independent database connections and backend integration tests. No recovery path may bypass the canonical lifecycle state or lock protocol.

## 14. Security requirements

- Writer receives only the six lifecycle function EXECUTE privileges and no direct reservation/lease/message DML.
- Restricted function owner is `NOLOGIN`; ownership and grants are explicit and least-privilege.
- Verify effective privileges, including PUBLIC and inherited role memberships.
- Privilege review must include SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER, schema CREATE, ownership, role membership, and function EXECUTE.
- Cleanup LOGIN role can execute only constrained cleanup function and cannot directly mutate tables.
- API roles cannot bypass archive/delete coordinators.
- Preserve authenticated read access and ownership RLS behavior.
- Fixed safe `search_path`; schema-qualify objects and sensitive functions.
- Qualify `pg_catalog.gen_random_uuid()` or explicitly preflight supported server/version/function resolution.
- Verify pgcrypto/hash implementation schema placement and function execute permissions.
- Never return raw database exceptions, SQL, role names, tokens, hashes, or pending payloads to clients.
- No reliance on session role alone as proof of user identity.
- No unreviewed SECURITY DEFINER function, trigger, or owner bypass.

## 15. Required verification gates before implementation approval

These gates are not satisfied merely because static SQL parsing or unit tests pass.

### 15.1 Contract and static checks

- Every function signature, result-column order, allowed outcome, and exact NULL shape matches this contract.
- Every row in the state/function matrix is tested.
- Both `RETRY_REQUIRED` source shapes are tested.
- Stored retryable-failed attempt 5 produces sanitized invariant error across reserve/claim/fail/status and never authorizes a claim.
- Active attempt-five `ai_unavailable` persists exhaustion exactly.
- `generation_failed` at attempts 1 and 5 remains terminal generation failure.
- No sixth claim.
- Completed replay precedes stale-token and archive rejection.
- Payload mismatch precedence is verified before alternate conversation lookup/lock/disclosure.
- Hash vectors and response size checks match across Python/PostgreSQL.
- Strict HTTP request/response schemas and status mappings are tested.
- Unknown outcome, wrong column count/order/type, malformed NULL shape, zero/multiple rows, and naive timestamps fail closed.

### 15.2 Independent-connection concurrency tests

Run using separate database connections, with deterministic barriers where necessary:

- Same user + same request UUID + same payload concurrently.
- Same user + same request UUID + different conversation IDs.
- Same user + same request UUID + different payloads.
- Different request IDs targeting the same conversation.
- Active and expired lease contention.
- Reserve/claim/renew/fail/complete races.
- Completed replay against archive.
- Pending/retryable request against archive.
- Lifecycle calls against cleanup.
- Lifecycle calls against conversation hard deletion.
- Lifecycle calls against account deletion.
- NULL-conversation completion racing with archive/delete of the candidate conversation where applicable.
- Unique-index waits, FK key-share locks, RESTRICT/CASCADE effects, trigger behavior, and commit-time checks.
- Confirm no deadlocks, token theft, duplicate logical messages, orphan rows, or unauthorized provider invocation.

### 15.3 Hosted Supabase / environment evidence

Before production approval, verify in a non-production hosted environment:

- Actual PostgreSQL version and transaction isolation at the RPC/driver boundary; `READ COMMITTED` must apply to the lifecycle call, and the re-read must occur in a separate command with a fresh statement snapshot.
- `private.user_lifecycle_guards` ownership, shared/exclusive row-lock privileges, backfill completeness, registration provisioning and missing-row fail-closed behavior.
- Auth deletion transaction semantics, trigger identity/privileges, exclusive guard acquisition, cascades, rollback, and behavior with multiple child rows.
- Exact deployed FK definitions, actions, deferrability, validation, and supporting indexes.
- Triggers, owners, SECURITY DEFINER settings, fixed search paths, RLS, grants, role memberships, PUBLIC privileges, pooler/PostgREST role identity.
- Writer/cleanup/owner role provisioning and effective privileges.
- `pgcrypto`/SHA-256 availability, schema placement, and execute privileges.
- UTF-8 server encoding.
- `gen_random_uuid()` resolution and server-version compatibility.
- Existing API access paths and any legacy writer that can bypass lifecycle functions.
- Account and conversation deletion behavior, including absence of partial/surviving data.

### 15.4 Gemini overlap limitation

The lease protocol cannot stop an already-running Gemini call after lease expiry. Before claiming provider-call exclusivity, implement and verify an explicit provider-call overlap strategy (for example, provider idempotency if supported, or a design that prevents a new provider call until the old one is known to have ended). A database fencing token alone only protects database writes. Until then, document possible overlapping external calls and do not claim exactly-once Gemini execution.

## 16. Known implementation gaps and blockers

The following were identified during earlier reviews and remain open unless separately proven closed by current evidence:

1. **Privilege audit:** prior checks omitted TRUNCATE, REFERENCES, and TRIGGER; must inspect all effective table/column/schema/function privileges, PUBLIC, memberships, ownership, and role inheritance.
2. **Physical lock order:** earlier migration/proposal did not implement the corrected request-identity-before-conversation advisory protocol. Current C2 functions were reported not to implement the new protocol.
3. **Cleanup coordination:** existing cleanup was reported to lock reservations before taking required advisory coordination locks; must be redesigned.
4. **Archive coordinator:** no verified archive implementation/coordinator was established.
5. **Conversation delete coordinator:** no verified safe coordinator was established; direct delete must be prohibited.
6. **Account deletion:** Auth trigger/cascade ordering and restricted-owner key-share privilege are unverified; RESTRICT references require deliberate purge/coordination.
7. **Hash precedence:** existing migration review found missing/unowned conversation handling could precede same-request hash comparison.
8. **Completed replay precedence:** existing review found response validation could precede completed replay; stored completion must be replayed first.
9. **C1 catalog preflight:** prior preflight did not fully compare constraint/index definitions and must be expanded.
10. **Cleanup EXECUTE allowlist:** effective execute access to other private functions was not fully checked.
11. **UUID function qualification:** unqualified `gen_random_uuid()` was identified; qualify or preflight.
12. **Hosted roles and pooler:** restricted owner, writer/cleanup roles, migration executor, PostgREST/pooler identity and grants remain environment-dependent and unverified.
13. **Legacy backend cutover:** prior review found Gemini-before-persistence legacy flow, no request ID integration, no status endpoint, and no atomic lifecycle orchestration. Cutover is not complete.
14. **Provider overlap:** lease fencing cannot stop external Gemini calls already in flight.
15. **Tests:** static migration tests and AST parsing previously passed, but PostgreSQL integration/concurrency tests were not run.

Do not mark any item closed based only on a proposed design, static parse, or Copilot report. Closure requires concrete current evidence and the relevant tests.

## 17. Required test checklist

At minimum, tests must cover:

- [ ] Initial claim count 1.
- [ ] Attempts 1–4 expiry/recovery increment.
- [ ] Retryable-failed attempts 1–4 reserve shape (`ai_unavailable`, `failed_at=NULL`).
- [ ] Expired-pending attempts 1–4 reserve shape (failure code NULL, `failed_at=NULL`).
- [ ] Both retry-required paths require subsequent identical-payload claim.
- [ ] Reserve `RETRY_REQUIRED` never directly authorizes Gemini.
- [ ] Only confirmed committed `CLAIMED` authorizes Gemini.
- [ ] Stored retryable-failed attempt 5 is invariant error, never claim/exhaustion.
- [ ] Expired pending attempt 5 status is read-only exhaustion with NULL `failed_at`.
- [ ] Reserve/claim after expired attempt 5 persists exhaustion.
- [ ] Active attempt 5 + `ai_unavailable` persists exhaustion and deletes lease.
- [ ] `generation_failed` at attempts 1 and 5 remains `FAILED_TERMINAL`.
- [ ] No sixth claim.
- [ ] Stale/expired token loses.
- [ ] Competing request cannot steal active or expired lease.
- [ ] Same request UUID/different conversation race is serialized by request identity lock.
- [ ] Payload mismatch precedes alternate conversation lookup/lock/disclosure.
- [ ] Completed replay returns stored fields even after archive.
- [ ] Completed replay precedes stale-token rejection.
- [ ] Archive invalidates pending/retryable claim and stale provider cannot persist.
- [ ] New request against archived conversation is rejected.
- [ ] Cleanup uses common advisory lock protocol and rechecks eligibility.
- [ ] Conversation delete coordinator acquires advisory lock before row lock.
- [ ] Account deletion race tests prove no deadlock/partial/surviving data.
- [ ] Exact NULL shape validation for every outcome.
- [ ] UTF-8 hash and response-size parity.
- [ ] GET returns 200 for all recognized states.
- [ ] Ambiguous claim commit never triggers Gemini without confirmed claim.
- [ ] Ambiguous completion resolves through status without blind regeneration.
- [ ] Independent-connection FK/unique/trigger/concurrency tests pass.
- [ ] Effective privileges and hosted Supabase assumptions are verified.

## 18. Revision 6 change log from Revision 5

1. Replaced the old reservation-first lock order with the normative user barrier → request-identity advisory lock → canonical conversation advisory lock → fresh READ COMMITTED re-read → conversation row → reservation row → lease row → messages/completion order.
2. Added request-identity advisory locking before conversation locking to resolve same request UUID submitted concurrently with different conversation IDs.
3. Added completed replay precedence after hash validation and before archive rejection or conversation-row locking.
4. Added the completed replay/archive race analysis.
5. Added the NULL-conversation completion lock protocol, including candidate conversation advisory lock before reservation row lock.
6. Required cleanup to participate in the same advisory lock protocol before row locks.
7. Added archive state and semantics: `archived_at`, terminalization/invalidation of pending/retryable work, preservation of completed and existing terminal states, and rejection of new requests.
8. Added archive HTTP 409 mapping.
8a. Added `conversation_archived` as an explicit terminal reservation failure code and `CONVERSATION_ARCHIVED` outcome for reserve, claim, and status, with exact result shape and stale-operation behavior.
9. Replaced the proposed `auth.users FOR KEY SHARE` barrier with the accepted private `user_lifecycle_guards` table: shared locks for normal lifecycle/archive/cleanup operations and an exclusive lock for account deletion.
10. Added guard-row backfill/provisioning, missing-row fail-closed behavior, and explicit Supabase Auth trigger/cascade verification gates.
11. Clarified ambiguous claim commit: an unknown commit may consume an attempt, but does not authorize Gemini without a confirmed committed `CLAIMED`.
12. Added a claim-outcome-unknown HTTP response and recovery behavior.
13. Expanded security privilege checks to include TRUNCATE, REFERENCES, TRIGGER, schema CREATE, effective EXECUTE, PUBLIC grants, role membership, and ownership.
14. Expanded catalog, trigger, FK, index, RLS, pooler, and hosted-environment verification requirements.
15. Preserved Revision 5's canonical hash, hash vectors, six function signatures/result columns, core reservation state shapes, attempt-five rules, HTTP contracts, response limits, and retention periods except where explicitly extended above.

---

**Completion statement:** This document is the consolidated Revision 6 design baseline. It is not evidence that the migration, backend, frontend, deletion coordinators, hosted roles, or production environment implement it. Implementation readiness requires resolving the blockers and passing the verification gates in Section 15.
