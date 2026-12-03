import application/classify

pub type Failure {
  DomainRejected
  DomainUnavailable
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
fn database_save(value: Int) -> String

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

pub fn run(value: Int) -> Result(Nil, Failure) {
  case classify.positive(value) {
    Ok(False) -> Error(DomainRejected)
    Error(_) -> Error(DomainUnavailable)
    Ok(True) ->
      case database_save(value) {
        "saved" -> Ok(Nil)
        "unknown" -> Error(CommitUnknown)
        _ -> Error(StorageUnavailable)
      }
  }
}
