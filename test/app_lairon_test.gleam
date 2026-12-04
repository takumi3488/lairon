import gleam/http
import gleeunit
import transport/routes

pub fn main() {
  gleeunit.main()
}

pub fn enforces_postgres_bigint_maximum_test() {
  assert routes.parse_stored_value("9223372036854775807")
    == Ok(9_223_372_036_854_775_807)
  assert routes.parse_stored_value("9223372036854775808") == Error(Nil)
  assert routes.parse_stored_value("not-an-integer") == Error(Nil)
}

pub fn selects_known_route_methods_test() {
  assert routes.method_for_segment("positive") == Ok(http.Get)
  assert routes.method_for_segment("positives") == Ok(http.Post)
  assert routes.method_for_segment("unknown") == Error(Nil)
}

pub fn parses_bearer_scheme_case_insensitively_test() {
  assert routes.parse_bearer("Bearer token") == Ok("token")
  assert routes.parse_bearer("bearer token") == Ok("token")
  assert routes.parse_bearer("Basic token") == Error(Nil)
  assert routes.parse_bearer("Bearer") == Error(Nil)
}
