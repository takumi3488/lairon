// Bounded model of the POST /positives/{value} Idempotency-Key contract.
module idempotency {
  type Principal = P1 | P2
  type Key = K1 | K2
  type Value = V1 | V2
  type Scope = S11 | S12 | S21 | S22
  type Client = C1 | C2
  type TxStatus = Idle | Ready | InFlight | Waiting | DoneSaved | DoneReplay |
    DoneReused | DoneInProgress | DoneUnknown | DoneUnauthorized | DoneForbidden |
    DoneBadValue | DoneNonpositive | DoneMissingKey | DoneInvalidKey | DoneUnavailable
  type Auth = NoSession | Reader | Writer | AuthUnavailable
  type PathValue = MalformedValue | NonpositiveValue | ValidValue
  type KeyInput = MissingKey | MalformedKey | ValidKey
  type Ack = Acknowledged | LostCommitted | LostAborted
  type Row = { present: bool, value: Value, expires: int, commitId: int, commitAt: int }
  type Lock = { held: bool, owner: Client }
  type Tx = { status: TxStatus, scope: Scope, value: Value, started: int }
  type Positive = { scope: Scope, value: Value, commitId: int }
  type State = {
    now: int,
    rows: Scope -> Row,
    locks: Scope -> Lock,
    positives: Set[Positive],
    nextCommit: int,
    c1: Tx,
    c2: Tx,
    c1CommitSends: int,
    c2CommitSends: int
  }
  var s: State

  // S11=(P1,K1), S12=(P1,K2), S21=(P2,K1), S22=(P2,K2).
  def txOf(client: Client): Tx = if (client == C1) s.c1 else s.c2
  pure def scope(principal: Principal, key: Key): Scope =
    if (principal == P1) (if (key == K1) S11 else S12)
    else (if (key == K1) S21 else S22)
  // Abstract time units: TTL is the 24 h retention, LEASE the maximum DB lease
  // (4.5 s, rounded up). expires_at = insert time + TTL + LEASE, so a key stays
  // live for at least TTL after its COMMIT, which happens within LEASE of the insert.
  pure val TTL = 24
  pure val LEASE = 1
  def setTx(client: Client, status: TxStatus, sc: Scope, value: Value): State =
    if (client == C1) s.with("c1", { status: status, scope: sc, value: value, started: s.c1.started })
    else s.with("c2", { status: status, scope: sc, value: value, started: s.c2.started })
  def startTx(client: Client, sc: Scope, value: Value): State =
    if (client == C1) s.with("c1", { status: InFlight, scope: sc, value: value, started: s.now })
    else s.with("c2", { status: InFlight, scope: sc, value: value, started: s.now })
  pure def emptyRow: Row = { present: false, value: V1, expires: 0, commitId: 0, commitAt: 0 }
  // Every write transaction also deletes a bounded batch (here: one) of other expired keys.
  def expiredOther(rows: Scope -> Row, target: Scope, sc: Scope): bool =
    sc != target and rows.get(sc).present and rows.get(sc).expires <= s.now
  def purgeBatch(rows: Scope -> Row, target: Scope): Scope -> Row =
    if (expiredOther(rows, target, S11)) rows.set(S11, emptyRow)
    else if (expiredOther(rows, target, S12)) rows.set(S12, emptyRow)
    else if (expiredOther(rows, target, S21)) rows.set(S21, emptyRow)
    else if (expiredOther(rows, target, S22)) rows.set(S22, emptyRow)
    else rows
  def retentionAtLeastTtl(sc: Scope): bool =
    not(s.rows.get(sc).present) or s.rows.get(sc).expires >= s.rows.get(sc).commitAt + TTL
  pure def freeLock: Lock = { held: false, owner: C1 }
  pure def heldLock(client: Client): Lock = { held: true, owner: client }
  def live(sc: Scope): bool = s.rows.get(sc).present and s.rows.get(sc).expires > s.now
  def positiveCount(sc: Scope): int = s.positives.filter(p => p.scope == sc).size()
  def currentPositiveCount(sc: Scope): int =
    if (not(s.rows.get(sc).present)) 0
    else s.positives.filter(p =>
      p.scope == sc and p.value == s.rows.get(sc).value and
        p.commitId == s.rows.get(sc).commitId).size()
  def rowHasAtomicPositive(sc: Scope): bool =
    not(s.rows.get(sc).present) or s.positives.contains({
      scope: sc, value: s.rows.get(sc).value, commitId: s.rows.get(sc).commitId
    })
  def currentKeyHasOnePositive(sc: Scope): bool =
    not(live(sc)) or currentPositiveCount(sc) == 1
  def currentKeyBindsOneValue(sc: Scope): bool =
    not(s.rows.get(sc).present) or s.positives.forall(p =>
      p.scope != sc or p.commitId != s.rows.get(sc).commitId or p.value == s.rows.get(sc).value)

  action init = s' = {
    now: 0,
    rows: Map(S11 -> emptyRow, S12 -> emptyRow, S21 -> emptyRow, S22 -> emptyRow),
    locks: Map(S11 -> freeLock, S12 -> freeLock, S21 -> freeLock, S22 -> freeLock),
    positives: Set(), nextCommit: 1,
    c1: { status: Idle, scope: S11, value: V1, started: 0 },
    c2: { status: Idle, scope: S11, value: V1, started: 0 },
    c1CommitSends: 0, c2CommitSends: 0
  }

  // Authentication precedes value/domain validation, which precedes key validation.
  action checkRequest(client: Client, auth: Auth, pathValue: PathValue,
    keyInput: KeyInput, value: Value): bool = all {
    txOf(client).status == Idle,
    val status = if (auth == NoSession) DoneUnauthorized
      else if (auth == Reader) DoneForbidden
      else if (auth == AuthUnavailable) DoneUnavailable
      else if (pathValue == MalformedValue) DoneBadValue
      else if (pathValue == NonpositiveValue) DoneNonpositive
      else if (keyInput == MissingKey) DoneMissingKey
      else if (keyInput == MalformedKey) DoneInvalidKey
      else Ready
    s' = setTx(client, status, S11, value)
  }
  action reset(client) = all {
    txOf(client).status != Idle and txOf(client).status != InFlight and txOf(client).status != Waiting,
    s' = if (client == C1) setTx(client, Idle, S11, V1).with("c1CommitSends", 0)
         else setTx(client, Idle, S11, V1).with("c2CommitSends", 0)
  }

  // Expiry is judged at the current time (clock_timestamp()), also after a lock wait.
  // An expired row for the same scope is replaced, so the request is saved as new.
  // A live key replays only its original value; an in-flight request with the same
  // scope waits on its unique lock.
  action submit(client, principal, key) = all {
    txOf(client).status == Ready,
    s' = if (s.rows.get(scope(principal, key)).present and
      s.rows.get(scope(principal, key)).expires > s.now) {
      if (s.rows.get(scope(principal, key)).value == txOf(client).value)
        setTx(client, DoneReplay, scope(principal, key), txOf(client).value)
      else setTx(client, DoneReused, scope(principal, key), txOf(client).value)
    } else if (s.locks.get(scope(principal, key)).held) {
      setTx(client, Waiting, scope(principal, key), txOf(client).value)
        .with("rows", s.rows.set(scope(principal, key), emptyRow))
    } else {
      startTx(client, scope(principal, key), txOf(client).value)
        .with("rows", purgeBatch(s.rows, scope(principal, key)).set(scope(principal, key), emptyRow))
        .with("locks", s.locks.set(scope(principal, key), heldLock(client)))
    }
  }

  // COMMIT is sent once. Lost ACK models either durable result; the server never
  // resends it. An HTTP retry is a new transaction using the same scope and key.
  action finish(client, ack) = all {
    txOf(client).status == InFlight,
    s.locks.get(txOf(client).scope).held and s.locks.get(txOf(client).scope).owner == client,
    s.now <= txOf(client).started + LEASE,
    val base = setTx(client, if (ack == Acknowledged) DoneSaved else DoneUnknown,
        txOf(client).scope, txOf(client).value)
      .with("rows", s.rows.set(txOf(client).scope, if (ack == LostAborted) emptyRow else {
        present: true, value: txOf(client).value, expires: txOf(client).started + TTL + LEASE,
        commitId: s.nextCommit, commitAt: s.now
      }))
      .with("positives", if (ack == LostAborted) s.positives else s.positives.union(Set({
        scope: txOf(client).scope, value: txOf(client).value, commitId: s.nextCommit
      })))
      .with("nextCommit", if (ack == LostAborted) s.nextCommit else s.nextCommit + 1)
      .with("locks", s.locks.set(txOf(client).scope, freeLock))
    s' = if (client == C1) base.with("c1CommitSends", s.c1CommitSends + 1)
         else base.with("c2CommitSends", s.c2CommitSends + 1)
  }

  action resolveWait(client) = all {
    txOf(client).status == Waiting,
    not(s.locks.get(txOf(client).scope).held),
    s' = if (live(txOf(client).scope)) {
      if (s.rows.get(txOf(client).scope).value == txOf(client).value)
        setTx(client, DoneReplay, txOf(client).scope, txOf(client).value)
      else setTx(client, DoneReused, txOf(client).scope, txOf(client).value)
    } else startTx(client, txOf(client).scope, txOf(client).value)
      .with("rows", purgeBatch(s.rows, txOf(client).scope).set(txOf(client).scope, emptyRow))
      .with("locks", s.locks.set(txOf(client).scope, heldLock(client)))
  }
  action timeoutWait(client) = all {
    txOf(client).status == Waiting,
    s.locks.get(txOf(client).scope).held,
    s' = setTx(client, DoneInProgress, txOf(client).scope, txOf(client).value)
  }
  action abort(client) = all {
    txOf(client).status == InFlight,
    s.locks.get(txOf(client).scope).held and s.locks.get(txOf(client).scope).owner == client,
    s' = setTx(client, DoneUnavailable, txOf(client).scope, txOf(client).value)
      .with("rows", s.rows.set(txOf(client).scope, emptyRow))
      .with("locks", s.locks.set(txOf(client).scope, freeLock))
  }
  action advanceClock(hours) = all { hours > 0, s' = s.with("now", s.now + hours) }
  // Observation step for reject traces: enabled only when the key row is gone.
  action observeRemoved(sc) = all { not(s.rows.get(sc).present), s' = s }
  // Represents an illegal second insert while a live key already exists.
  action illegalSecondInsert(sc, value) = all {
    not(live(sc)),
    s' = s.with("positives", s.positives.union(Set({
      scope: sc, value: value, commitId: s.nextCommit
    }))).with("nextCommit", s.nextCommit + 1)
  }

  invariant atomicKeyWrite = rowHasAtomicPositive(S11) and rowHasAtomicPositive(S12) and
    rowHasAtomicPositive(S21) and rowHasAtomicPositive(S22)
  invariant onePositivePerLiveKey = currentKeyHasOnePositive(S11) and
    currentKeyHasOnePositive(S12) and currentKeyHasOnePositive(S21) and currentKeyHasOnePositive(S22)
  invariant keyBindsOneValue = currentKeyBindsOneValue(S11) and currentKeyBindsOneValue(S12) and
    currentKeyBindsOneValue(S21) and currentKeyBindsOneValue(S22)
  invariant noDoubleCommitSend = s.c1CommitSends <= 1 and s.c2CommitSends <= 1
  invariant keptAtLeastTtl = retentionAtLeastTtl(S11) and retentionAtLeastTtl(S12) and
    retentionAtLeastTtl(S21) and retentionAtLeastTtl(S22)

  action step = any {
    checkRequest(C1, NoSession, ValidValue, MissingKey, V1),
    checkRequest(C1, Reader, ValidValue, MissingKey, V1),
    checkRequest(C1, AuthUnavailable, ValidValue, ValidKey, V1),
    checkRequest(C1, Writer, MalformedValue, MissingKey, V1),
    checkRequest(C1, Writer, NonpositiveValue, MissingKey, V1),
    checkRequest(C1, Writer, ValidValue, MissingKey, V1),
    checkRequest(C1, Writer, ValidValue, MalformedKey, V1),
    checkRequest(C1, Writer, ValidValue, ValidKey, V1),
    checkRequest(C2, Writer, ValidValue, ValidKey, V2),
    submit(C1, P1, K1), submit(C1, P1, K2), submit(C1, P2, K1),
    submit(C2, P1, K1), submit(C2, P2, K1),
    finish(C1, Acknowledged), finish(C1, LostCommitted), finish(C1, LostAborted), abort(C1),
    finish(C2, Acknowledged), finish(C2, LostCommitted), finish(C2, LostAborted), abort(C2),
    resolveWait(C1), resolveWait(C2), timeoutWait(C1), timeoutWait(C2),
    reset(C1), reset(C2), advanceClock(1), advanceClock(TTL + LEASE)
  }

  run keyScopeIndependentTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, Acknowledged)).then(reset(C1))
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V2)).then(submit(C1, P2, K1))
    .then(finish(C1, Acknowledged)).then(reset(C1))
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V2)).then(submit(C1, P1, K2))
    .then(finish(C1, Acknowledged))
    .expect(positiveCount(S11) == 1 and positiveCount(S21) == 1 and positiveCount(S12) == 1)

  run sameKeyReplayTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, Acknowledged))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .expect(s.c2.status == DoneReplay and s.c2.value == V1 and positiveCount(S11) == 1)

  run differentValueReusedTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, Acknowledged))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V2)).then(submit(C2, P1, K1))
    .expect(s.c2.status == DoneReused and positiveCount(S11) == 1)

  run validationOrderTest = init
    .then(checkRequest(C1, NoSession, MalformedValue, MissingKey, V1))
    .expect(s.c1.status == DoneUnauthorized).then(reset(C1))
    .then(checkRequest(C1, Reader, MalformedValue, MissingKey, V1))
    .expect(s.c1.status == DoneForbidden).then(reset(C1))
    .then(checkRequest(C1, Writer, MalformedValue, MissingKey, V1))
    .expect(s.c1.status == DoneBadValue).then(reset(C1))
    .then(checkRequest(C1, Writer, NonpositiveValue, MissingKey, V1))
    .expect(s.c1.status == DoneNonpositive).then(reset(C1))
    .then(checkRequest(C1, Writer, ValidValue, MissingKey, V1))
    .expect(s.c1.status == DoneMissingKey).then(reset(C1))
    .then(checkRequest(C1, Writer, ValidValue, MalformedKey, V1))
    .expect(s.c1.status == DoneInvalidKey and positiveCount(S11) == 0 and
      not(s.rows.get(S11).present) and not(s.locks.get(S11).held))

  run unknownCommittedRetryTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, LostCommitted))
    .expect(s.c1.status == DoneUnknown and positiveCount(S11) == 1)
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .expect(s.c2.status == DoneReplay and positiveCount(S11) == 1)

  run unknownNotCommittedRetryTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, LostAborted))
    .expect(s.c1.status == DoneUnknown and positiveCount(S11) == 0)
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .then(finish(C2, Acknowledged))
    .expect(s.c2.status == DoneSaved and positiveCount(S11) == 1)

  run concurrentWaitReplayTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .expect(s.c2.status == Waiting).then(finish(C1, Acknowledged)).then(resolveWait(C2))
    .expect(s.c2.status == DoneReplay and positiveCount(S11) == 1)

  run concurrentMismatchTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V2)).then(submit(C2, P1, K1))
    .then(finish(C1, Acknowledged)).then(resolveWait(C2))
    .expect(s.c2.status == DoneReused and positiveCount(S11) == 1)

  run concurrentAbortProceedsTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .then(finish(C1, LostAborted)).then(resolveWait(C2))
    .expect(s.c2.status == InFlight).then(finish(C2, Acknowledged))
    .expect(positiveCount(S11) == 1 and s.c2.status == DoneSaved)

  run concurrentTimeoutTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V2)).then(submit(C2, P1, K1))
    .then(timeoutWait(C2)).expect(s.c2.status == DoneInProgress and positiveCount(S11) == 0)
    .then(finish(C1, Acknowledged)).expect(s.c2.status == DoneInProgress and positiveCount(S11) == 1)

  run expiryReuseTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, Acknowledged)).then(advanceClock(TTL + LEASE))
    .expect(not(live(S11)) and positiveCount(S11) == 1)
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V2)).then(submit(C2, P1, K1))
    .then(finish(C2, Acknowledged))
    .expect(s.c2.status == DoneSaved and positiveCount(S11) == 2)

  run unavailableBeforeTransactionTest = init
    .then(checkRequest(C1, AuthUnavailable, ValidValue, ValidKey, V1))
    .expect(s.c1.status == DoneUnavailable and positiveCount(S11) == 0 and
      not(s.rows.get(S11).present) and not(s.locks.get(S11).held))

  run unavailableRollbackTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(abort(C1))
    .expect(s.c1.status == DoneUnavailable and not(s.rows.get(S11).present) and positiveCount(S11) == 0)

  run expiredUnknownMayDuplicateTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, LostCommitted)).then(advanceClock(TTL + LEASE))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .then(finish(C2, Acknowledged))
    .expect(positiveCount(S11) == 2)

  run commitLateInLeaseKeepsTtlTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(advanceClock(LEASE)).then(finish(C1, Acknowledged))
    .expect(s.rows.get(S11).commitAt == LEASE and s.rows.get(S11).expires == TTL + LEASE)
    .then(advanceClock(TTL - 1)).expect(live(S11))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .expect(s.c2.status == DoneReplay and positiveCount(S11) == 1)

  run expiredSameKeySavesAgainTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, Acknowledged)).then(advanceClock(TTL + LEASE))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .then(finish(C2, Acknowledged))
    .expect(s.c2.status == DoneSaved and positiveCount(S11) == 2 and live(S11))

  run writePurgesOtherExpiredKeyTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K2))
    .then(finish(C1, Acknowledged)).then(reset(C1)).then(advanceClock(TTL + LEASE))
    .expect(s.rows.get(S12).present and not(live(S12)))
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V2)).then(submit(C1, P1, K1))
    .expect(not(s.rows.get(S12).present) and positiveCount(S12) == 1)

  run waitThenExpiredUsesCurrentTimeTest = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .then(finish(C1, Acknowledged)).then(advanceClock(TTL + LEASE)).then(resolveWait(C2))
    .expect(s.c2.status == InFlight and not(s.rows.get(S11).present))

  // Each reject trace ends at the forbidden action and must fail with QNT511.
  run rejectCommitAfterLease = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(advanceClock(LEASE + 1)).then(finish(C1, Acknowledged))
  run rejectLiveKeyPurgedByOtherWrite = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K2))
    .then(finish(C1, Acknowledged)).then(reset(C1)).then(advanceClock(TTL))
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V2)).then(submit(C1, P1, K1))
    .then(observeRemoved(S12))
  run rejectSecondLiveInsert = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, Acknowledged)).expect(live(S11)).then(illegalSecondInsert(S11, V2))
  run rejectReplayDifferentValue = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, Acknowledged)).then(checkRequest(C2, Writer, ValidValue, ValidKey, V2))
    .then(submit(C2, P1, K1)).expect(s.c2.status == DoneReused).then(finish(C2, Acknowledged))
  run rejectCommitResendAfterUnknown = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(finish(C1, LostCommitted)).expect(s.c1CommitSends == 1).then(finish(C1, Acknowledged))
  run rejectTimeoutAfterCommit = init
    .then(checkRequest(C1, Writer, ValidValue, ValidKey, V1)).then(submit(C1, P1, K1))
    .then(checkRequest(C2, Writer, ValidValue, ValidKey, V1)).then(submit(C2, P1, K1))
    .then(finish(C1, Acknowledged)).then(resolveWait(C2))
    .expect(s.c2.status == DoneReplay).then(timeoutWait(C2))
  run rejectWriteWithoutValidatedKey = init
    .then(checkRequest(C1, Writer, ValidValue, MissingKey, V1))
    .expect(s.c1.status == DoneMissingKey).then(submit(C1, P1, K1))
}
