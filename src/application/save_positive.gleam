import application/classify

pub type Write {
  Saved
  Replayed
}

pub type Failure {
  DomainRejected
  DomainUnavailable
  MissingKey
  InvalidKey
  KeyReused
  KeyInProgress
  StorageUnavailable
  CommitUnknown
}

pub type Role {
  Writer
  Reader
}

pub type SessionFailure {
  InvalidSession
  SessionUnavailable
}

@external(erlang, "app_db", "start")
fn start_database() -> Nil

@external(erlang, "app_db", "role")
fn database_role(token: String) -> String

@external(erlang, "app_db", "save_positive")
fn database_save(value: Int, token: String, key: String) -> String

pub fn start() -> Nil {
  start_database()
}

pub fn role(token: String) -> Result(Role, SessionFailure) {
  case database_role(token) {
    "writer" -> Ok(Writer)
    "reader" -> Ok(Reader)
    "invalid" -> Error(InvalidSession)
    _ -> Error(SessionUnavailable)
  }
}

/// Value checks come before the Idempotency-Key checks; `token` is the
/// authenticated writer session that scopes the key.
pub fn run(
  value: Int,
  token: String,
  key: Result(String, Nil),
) -> Result(Write, Failure) {
  case classify.positive(value), key {
    Ok(False), _ -> Error(DomainRejected)
    Error(_), _ -> Error(DomainUnavailable)
    Ok(True), Error(_) -> Error(MissingKey)
    Ok(True), Ok(key) ->
      case database_save(value, token, key) {
        "saved" -> Ok(Saved)
        "replayed" -> Ok(Replayed)
        "invalid_key" -> Error(InvalidKey)
        "reused" -> Error(KeyReused)
        "in_progress" -> Error(KeyInProgress)
        "unknown" -> Error(CommitUnknown)
        _ -> Error(StorageUnavailable)
      }
  }
}
