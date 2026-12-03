// features.qnt — state model for the five features in the generated Gleam template.
// Transport handles wire admission and WS sequencing; application maps domain and
// storage outcomes; bridge owns session lookup and DB leases; Cure stays pure.
module features {
  type Access = Omitted | Public | Protected
  type Role = Writer | Reader
  type Session = Pending | Active(Role) | Expired | Revoked
  type Socket = NotConnected | AwaitingAuth | Ready | Closed
  type Tx = NotStarted | Open | Committing | Committed | RolledBack | Unknown | Abandoned
  type Lease = NoLease | Held | Returned | Discarded
  type Decision = NotRun | Allowed | Unauthorized | Forbidden | NotFound | BadPath | Rejected | Saved | UnknownResult | Unavailable
  type Path = Missing | InvalidPath | ValidPath
  type Storage = WriteSaved | CommitAckLost | StorageUnavailable
  type State = { session: Session, socket: Socket, nextSeq: int, decision: Decision,
    writeReady: bool, tx: Tx, lease: Lease, terminalSends: int }
  var s: State

  pure def registerable(access: Access): bool = access != Omitted
  pure def active(session: Session): bool = session == Active(Writer) or session == Active(Reader)
  pure def decide(access: Access, session: Session): Decision =
    if (access == Public) Allowed
    else if (access == Omitted or not(active(session))) Unauthorized
    else if (session == Active(Writer)) Allowed else Forbidden

  // InvalidPath includes a protected integer above PostgreSQL bigint's maximum.
  // Unknown route first; on a match, auth before path details, then pure domain validation.
  pure def wireDecision(access: Access, session: Session, path: Path, positive: bool): Decision =
    if (path == Missing) NotFound
    else {
      val auth = decide(access, session)
      if (auth != Allowed) auth
      else if (path == InvalidPath) BadPath
      else if (not(positive)) Rejected
      else Allowed
    }

  action init = s' = { session: Pending, socket: NotConnected, nextSeq: 1,
                       decision: NotRun, writeReady: false, tx: NotStarted,
                       lease: NoLease, terminalSends: 0 }

  action request(access) = all {
    registerable(access),
    s' = s.with("decision", decide(access, s.session)).with("writeReady", false),
  }

  // No body is part of this protected operation. A positive result is only eligible
  // for a write after route, authentication, path, and Cure/domain checks succeed.
  action requestWire(access, path, positive) = all {
    registerable(access),
    val outcome = wireDecision(access, s.session, path, positive)
    s' = s.with("decision", outcome)
          .with("writeReady", access == Protected and outcome == Allowed),
  }

  // StorageUnavailable represents failure before a lease/transaction is acquired.
  // A saved write has one commit send and returned lease; a lost ACK is never retried.
  action persist(storage) = all {
    s.writeReady, s.tx == NotStarted, s.lease == NoLease,
    s' = if (storage == StorageUnavailable)
           s.with("decision", Unavailable).with("writeReady", false)
         else if (storage == WriteSaved)
           s.with("decision", Saved).with("writeReady", false).with("tx", Committed)
             .with("lease", Returned).with("terminalSends", s.terminalSends + 1)
         else
           s.with("decision", UnknownResult).with("writeReady", false).with("tx", Unknown)
             .with("lease", Discarded).with("terminalSends", s.terminalSends + 1),
  }

  // Credential verification and expiry clock are external inputs.
  // Sessions move Pending -> Active -> Expired|Revoked, never back.
  action activate(credentialOk, role) = all {
    credentialOk, s.session == Pending, s' = s.with("session", Active(role)),
  }
  // The session gate is linearized at lookup. Closed means no further messages
  // can be admitted; the actual idle socket closes when the next lookup runs.
  action invalidate(target) = all {
    active(s.session), target == Expired or target == Revoked,
    s' = s.with("session", target).with("socket",
      if (s.socket == AwaitingAuth or s.socket == Ready) Closed else s.socket),
  }

  // WebSocket authenticates first, then accepts only the expected sequence number.
  action connect = all {
    s.socket == NotConnected, s' = s.with("socket", AwaitingAuth),
  }
  action authenticate = all {
    s.socket == AwaitingAuth,
    s' = s.with("socket", if (decide(Protected, s.session) == Allowed) Ready else Closed),
  }
  action message(seq) = all {
    s.socket == Ready, s.session == Active(Writer), seq == s.nextSeq,
    s' = s.with("nextSeq", s.nextSeq + 1),
  }
  action disconnect = all {
    s.socket == AwaitingAuth or s.socket == Ready, s' = s.with("socket", Closed),
  }

  // A lease has one owner and at most one terminal send.
  action checkout = all {
    s.tx == NotStarted, s' = s.with("tx", Open).with("lease", Held),
  }
  action sendCommit = all {
    s.tx == Open, s.lease == Held,
    s' = s.with("tx", Committing).with("terminalSends", s.terminalSends + 1),
  }
  action commitAck = all {
    s.tx == Committing, s' = s.with("tx", Committed).with("lease", Returned),
  }
  action loseCommitAck = all {
    s.tx == Committing, s' = s.with("tx", Unknown).with("lease", Discarded),
  }
  action rollback(ack) = all {
    s.tx == Open, s.lease == Held,
    s' = s.with("tx", if (ack) RolledBack else Abandoned)
          .with("lease", if (ack) Returned else Discarded)
          .with("terminalSends", s.terminalSends + 1),
  }
  // Owner monitor/deadline fires and the pool discards the unsafe connection.
  action ownerDown = all {
    s.lease == Held,
    s' = s.with("tx", if (s.tx == Committing) Unknown else Abandoned)
          .with("lease", Discarded),
  }

  invariant wsSafety = (s.socket == Ready implies s.session == Active(Writer)) and s.nextSeq >= 1
  invariant txSafety = 0 <= s.terminalSends and s.terminalSends <= 1 and
    ((s.tx == Open or s.tx == Committing) == (s.lease == Held)) and
    ((s.tx == Committed or s.tx == RolledBack) == (s.lease == Returned)) and
    ((s.tx == Unknown or s.tx == Abandoned) == (s.lease == Discarded))

  // Randomized bounded simulation explores request, session, socket, and lease actions.
  action step = {
    nondet access = oneOf(Set(Omitted, Public, Protected))
    nondet role = oneOf(Set(Writer, Reader))
    nondet credentialOk = oneOf(Set(true, false))
    nondet path = oneOf(Set(Missing, InvalidPath, ValidPath))
    nondet positive = oneOf(Set(true, false))
    nondet seqNo = oneOf(0.to(4))
    nondet target = oneOf(Set(Expired, Revoked))
    nondet ack = oneOf(Set(true, false))
    nondet storage = oneOf(Set(WriteSaved, CommitAckLost, StorageUnavailable))
    any {
      requestWire(access, path, positive),
      activate(credentialOk, role),
      invalidate(target),
      connect,
      authenticate,
      message(seqNo),
      disconnect,
      checkout,
      sendCommit,
      commitAck,
      loseCommitAck,
      rollback(ack),
      ownerDown,
      persist(storage),
    }
  }

  run routeDecisionTest = init.then(request(Public)).expect(s.decision == Allowed)
    .then(request(Protected)).expect(s.decision == Unauthorized)
    .then(activate(true, Writer)).then(request(Protected)).expect(s.decision == Allowed)
  run readerDeniedTest = init.then(activate(true, Reader))
    .then(requestWire(Protected, InvalidPath, false)).expect(s.decision == Forbidden)
    .then(connect).then(authenticate).expect(s.socket == Closed)
  run wireAdmissionTest = init
    .then(requestWire(Public, ValidPath, true)).expect(s.decision == Allowed and not(s.writeReady))
    .then(requestWire(Protected, Missing, false)).expect(s.decision == NotFound)
    .then(requestWire(Protected, InvalidPath, false)).expect(s.decision == Unauthorized)
    .then(activate(true, Writer))
    .then(requestWire(Protected, InvalidPath, false)).expect(s.decision == BadPath)
    .then(requestWire(Protected, ValidPath, false))
    .expect(s.decision == Rejected and not(s.writeReady) and s.tx == NotStarted)
    .then(requestWire(Protected, ValidPath, true))
    .expect(s.decision == Allowed and s.writeReady)
  run domainRejectionTest = init.then(activate(true, Writer))
    .then(requestWire(Protected, ValidPath, false))
    .expect(s.decision == Rejected and s.tx == NotStarted and s.lease == NoLease and s.terminalSends == 0)
  run savedWriteTest = init.then(activate(true, Writer))
    .then(requestWire(Protected, ValidPath, true)).then(persist(WriteSaved))
    .expect(s.decision == Saved and s.tx == Committed and s.lease == Returned and s.terminalSends == 1)
  run unknownWriteTest = init.then(activate(true, Writer))
    .then(requestWire(Protected, ValidPath, true)).then(persist(CommitAckLost))
    .expect(s.decision == UnknownResult and s.tx == Unknown and s.lease == Discarded and s.terminalSends == 1)
  run unavailableWriteTest = init.then(activate(true, Writer))
    .then(requestWire(Protected, ValidPath, true)).then(persist(StorageUnavailable))
    .expect(s.decision == Unavailable and s.tx == NotStarted and s.lease == NoLease and s.terminalSends == 0)
  run expiredSocketTest = init.then(connect).then(activate(true, Writer)).then(authenticate)
    .then(message(1)).then(message(2)).expect(wsSafety and s.nextSeq == 3)
    .then(invalidate(Expired)).then(request(Protected))
    .expect(wsSafety and s.socket == Closed and s.decision == Unauthorized)
  run revokedSocketTest = init.then(activate(true, Writer)).then(connect).then(authenticate)
    .then(invalidate(Revoked)).expect(wsSafety and s.session == Revoked and s.socket == Closed)
  run deniedSocketTest = init.then(connect).then(authenticate).expect(s.socket == Closed)
  run disconnectTest = init.then(connect).then(disconnect).expect(s.socket == Closed)
  run commitTest = init.then(checkout).then(sendCommit).then(commitAck)
    .expect(txSafety and s.tx == Committed and s.lease == Returned and s.terminalSends == 1)
  run errorOrCooperativeCancelTest = init.then(checkout).then(rollback(true))
    .expect(txSafety and s.tx == RolledBack and s.lease == Returned and s.terminalSends == 1)
  run rollbackFailureTest = init.then(checkout).then(rollback(false))
    .expect(txSafety and s.tx == Abandoned and s.lease == Discarded and s.terminalSends == 1)
  run hardCancelOrOwnerDeathTest = init.then(checkout).then(ownerDown)
    .expect(txSafety and s.tx == Abandoned and s.lease == Discarded and s.terminalSends == 0)
  run ownerDeathAfterSendTest = init.then(checkout).then(sendCommit).then(ownerDown)
    .expect(txSafety and s.tx == Unknown and s.lease == Discarded and s.terminalSends == 1)
  run unknownCommitTest = init.then(checkout).then(sendCommit).then(loseCommitAck)
    .expect(txSafety and s.tx == Unknown and s.lease == Discarded and s.terminalSends == 1)

  // Each reject trace must fail at its final disabled action with QNT511.
  run rejectOmitted = init.expect(not(registerable(Omitted))).then(request(Omitted))
  run rejectWireOmitted = init.expect(not(registerable(Omitted)))
    .then(requestWire(Omitted, ValidPath, true))
  run rejectBadCredential = init.expect(s.session == Pending).then(activate(false, Writer))
  run rejectReactivation = init.then(activate(true, Writer)).then(invalidate(Expired))
    .expect(s.session == Expired).then(activate(true, Writer))
  run rejectUnauthenticatedMessage = init.then(connect).expect(s.socket == AwaitingAuth).then(message(1))
  run rejectOutOfOrder = init.then(activate(true, Writer)).then(connect).then(authenticate)
    .then(message(1)).expect(s.socket == Ready and s.nextSeq == 2).then(message(3))
  run rejectDuplicateMessage = init.then(activate(true, Writer)).then(connect).then(authenticate)
    .then(message(1)).expect(s.socket == Ready and s.nextSeq == 2).then(message(1))
  run rejectAfterDisconnect = init.then(activate(true, Writer)).then(connect).then(authenticate)
    .then(disconnect).expect(s.socket == Closed).then(message(1))
  run rejectAfterRevocation = init.then(activate(true, Writer)).then(connect).then(authenticate)
    .then(invalidate(Revoked)).expect(s.socket == Closed).then(message(1))
  run rejectAfterExpiry = init.then(activate(true, Writer)).then(connect).then(authenticate)
    .then(invalidate(Expired)).expect(s.socket == Closed).then(message(1))
  run rejectDoubleEnd = init.then(checkout).then(rollback(true))
    .expect(s.tx == RolledBack and s.terminalSends == 1).then(sendCommit)
  run rejectSecondCommit = init.then(checkout).then(sendCommit).then(commitAck)
    .expect(s.tx == Committed and s.terminalSends == 1).then(sendCommit)
  run rejectCommitResend = init.then(checkout).then(sendCommit).then(loseCommitAck)
    .expect(s.tx == Unknown and s.terminalSends == 1).then(sendCommit)
  run rejectRollbackAfterUnknown = init.then(checkout).then(sendCommit).then(loseCommitAck)
    .expect(s.tx == Unknown and s.terminalSends == 1).then(rollback(true))
  run rejectCheckoutSameScope = init.then(checkout).then(ownerDown)
    .expect(s.tx == Abandoned and s.lease == Discarded).then(checkout)
}
