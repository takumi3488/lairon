import application/classify
import application/save_positive
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/string
import wisp

const media_type = "application/json"

const outcome_field = "outcome"

const bearer_scheme = "bearer"

const max_stored_value = 9_223_372_036_854_775_807

type Reply {
  Reply(status: Int, outcome: String, description: String)
}

type Access {
  Public
  Protected
}

type Route {
  Route(
    segment: String,
    method: http.Method,
    access: Access,
    responses: List(#(String, List(Reply))),
  )
}

const positive = Reply(200, "positive", "Positive integer")

const saved = Reply(201, "saved", "Positive value saved")

const invalid =
  Reply(400, "invalid_integer", "Path value is not a supported integer")

const unauthenticated =
  Reply(401, "unauthenticated", "A valid bearer session is required")

const forbidden = Reply(403, "forbidden", "Writer permission is required")

const method_not_allowed =
  Reply(405, "method_not_allowed", "Method is not allowed")

const nonpositive = Reply(422, "nonpositive", "Integer is not positive")

const missing_key =
  Reply(400, "missing_idempotency_key", "Idempotency-Key header is required")

const invalid_key =
  Reply(
    400,
    "invalid_idempotency_key",
    "Idempotency-Key must be 1-64 of A-Z a-z 0-9 _ -",
  )

const key_in_progress =
  Reply(409, "idempotency_key_in_progress", "Same key is still being processed")

const key_reused =
  Reply(
    422,
    "idempotency_key_reused",
    "Key was already used with another value",
  )

const unknown = Reply(500, "unknown", "Commit outcome is unknown")

const unavailable = Reply(500, "unavailable", "Domain or storage unavailable")

const key_header = "idempotency-key"

const replayed_header = "idempotent-replayed"

fn routes() -> List(Route) {
  [
    Route("positive", http.Get, Public, [
      #("200", [positive]),
      #("400", [invalid]),
      #("405", [method_not_allowed]),
      #("422", [nonpositive]),
      #("500", [unavailable]),
    ]),
    Route("positives", http.Post, Protected, [
      #("201", [saved]),
      #("400", [invalid, missing_key, invalid_key]),
      #("401", [unauthenticated]),
      #("403", [forbidden]),
      #("405", [method_not_allowed]),
      #("409", [key_in_progress]),
      #("422", [nonpositive, key_reused]),
      #("500", [unknown, unavailable]),
    ]),
  ]
}

pub fn handle(req: wisp.Request, spec: String) -> wisp.Response {
  case request.path_segments(req) {
    ["openapi.json"] if req.method == http.Get -> wisp.json_response(spec, 200)
    ["openapi.json"] -> wrong_method(http.Get)
    [segment, value] ->
      case route_for_segment(segment) {
        Ok(route) -> serve(req, route, value)
        Error(_) -> wisp.not_found()
      }
    _ -> wisp.not_found()
  }
}

fn route_for_segment(segment: String) -> Result(Route, Nil) {
  list.find_map(routes(), fn(route) {
    case route.segment == segment {
      True -> Ok(route)
      False -> Error(Nil)
    }
  })
}

pub fn method_for_segment(segment: String) -> Result(http.Method, Nil) {
  case route_for_segment(segment) {
    Ok(route) -> Ok(route.method)
    Error(_) -> Error(Nil)
  }
}

pub fn parse_stored_value(value: String) -> Result(Int, Nil) {
  case int.parse(value) {
    Ok(parsed) if parsed > max_stored_value -> Error(Nil)
    Ok(parsed) -> Ok(parsed)
    Error(_) -> Error(Nil)
  }
}

pub fn parse_bearer(header: String) -> Result(String, Nil) {
  case string.split_once(header, " ") {
    Ok(#(scheme, token)) ->
      case string.lowercase(scheme) {
        "bearer" -> Ok(token)
        _ -> Error(Nil)
      }
    Error(_) -> Error(Nil)
  }
}

fn serve(req: wisp.Request, route: Route, value: String) -> wisp.Response {
  case req.method == route.method {
    False -> wrong_method(route.method)
    True ->
      case route.access {
        Public -> public_response(value)
        Protected -> protected_response(req, value)
      }
  }
}

fn public_response(value: String) -> wisp.Response {
  case int.parse(value) {
    Error(_) -> json_reply(invalid)
    Ok(parsed) ->
      case classify.positive(parsed) {
        Ok(True) -> json_reply(positive)
        Ok(False) -> json_reply(nonpositive)
        Error(_) -> json_reply(unavailable)
      }
  }
}

fn protected_response(req: wisp.Request, value: String) -> wisp.Response {
  case authorize(req) {
    Error(response) -> response
    Ok(token) ->
      case parse_stored_value(value) {
        Error(_) -> json_reply(invalid)
        Ok(parsed) ->
          case
            save_positive.run(
              parsed,
              token,
              request.get_header(req, key_header),
            )
          {
            Ok(save_positive.Saved) -> json_reply(saved)
            Ok(save_positive.Replayed) ->
              json_reply(saved) |> response.set_header(replayed_header, "true")
            Error(save_positive.DomainRejected) -> json_reply(nonpositive)
            Error(save_positive.DomainUnavailable) -> json_reply(unavailable)
            Error(save_positive.MissingKey) -> json_reply(missing_key)
            Error(save_positive.InvalidKey) -> json_reply(invalid_key)
            Error(save_positive.KeyReused) -> json_reply(key_reused)
            Error(save_positive.KeyInProgress) -> json_reply(key_in_progress)
            Error(save_positive.StorageUnavailable) -> json_reply(unavailable)
            Error(save_positive.CommitUnknown) -> json_reply(unknown)
          }
      }
  }
}

fn authorize(req: wisp.Request) -> Result(String, wisp.Response) {
  case request.get_header(req, "authorization") {
    Ok(header) ->
      case parse_bearer(header) {
        Ok(token) -> authorize_token(token)
        Error(_) -> Error(bearer_challenge())
      }
    Error(_) -> Error(bearer_challenge())
  }
}

fn authorize_token(token: String) -> Result(String, wisp.Response) {
  case save_positive.role(token) {
    Ok(save_positive.Writer) -> Ok(token)
    Ok(save_positive.Reader) -> Error(json_reply(forbidden))
    Error(save_positive.InvalidSession) -> Error(bearer_challenge())
    Error(save_positive.SessionUnavailable) -> Error(json_reply(unavailable))
  }
}

fn bearer_challenge() -> wisp.Response {
  json_reply(unauthenticated)
  |> response.set_header("www-authenticate", "Bearer")
}

fn wrong_method(method: http.Method) -> wisp.Response {
  json_reply(method_not_allowed)
  |> response.set_header("allow", http.method_to_string(method))
}

fn json_reply(reply: Reply) -> wisp.Response {
  wisp.json_response(
    json.object([#(outcome_field, json.string(reply.outcome))])
      |> json.to_string,
    reply.status,
  )
}

fn schema(reply: Reply) -> Json {
  json.object([
    #("type", json.string("object")),
    #("required", json.array([outcome_field], json.string)),
    #(
      "properties",
      json.object([
        #(outcome_field, json.object([#("const", json.string(reply.outcome))])),
      ]),
    ),
  ])
}

fn response_document(replies: List(Reply)) -> Json {
  let schemas = list.map(replies, schema)
  let schema = case schemas {
    [only] -> only
    _ -> json.object([#("oneOf", json.preprocessed_array(schemas))])
  }
  let headers = case replies {
    [reply] if reply.outcome == "unauthenticated" -> [
      #(
        "headers",
        json.object([
          #(
            "WWW-Authenticate",
            json.object([
              #("schema", json.object([#("type", json.string("string"))])),
            ]),
          ),
        ]),
      ),
    ]
    [reply] if reply.outcome == "saved" -> [
      #(
        "headers",
        json.object([
          #(
            "Idempotent-Replayed",
            json.object([
              #(
                "schema",
                json.object([
                  #("type", json.string("string")),
                  #("const", json.string("true")),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    ]
    _ -> []
  }
  json.object([
    #(
      "description",
      json.string(
        replies
        |> list.map(fn(reply) { reply.description })
        |> string.join(", "),
      ),
    ),
    #(
      "content",
      json.object([
        #(media_type, json.object([#("schema", schema)])),
      ]),
    ),
    ..headers
  ])
}

fn operation(route: Route) -> Json {
  let security = case route.access {
    Public -> []
    Protected -> [
      json.object([#(bearer_scheme, json.preprocessed_array([]))]),
    ]
  }
  let value_schema = case route.access {
    Public -> [#("type", json.string("integer"))]
    Protected -> [
      #("type", json.string("integer")),
      #("maximum", json.int(max_stored_value)),
    ]
  }
  let value_parameter =
    json.object([
      #("name", json.string("value")),
      #("in", json.string("path")),
      #("required", json.bool(True)),
      #("schema", json.object(value_schema)),
    ])
  let parameters = case route.access {
    Public -> [value_parameter]
    Protected -> [
      value_parameter,
      json.object([
        #("name", json.string("Idempotency-Key")),
        #("in", json.string("header")),
        #("required", json.bool(True)),
        #(
          "schema",
          json.object([
            #("type", json.string("string")),
            #("pattern", json.string("^[A-Za-z0-9_-]{1,64}$")),
          ]),
        ),
      ]),
    ]
  }
  let responses =
    list.map(route.responses, fn(entry) {
      let #(status, replies) = entry
      #(status, response_document(replies))
    })
  json.object([
    #("parameters", json.preprocessed_array(parameters)),
    #("security", json.preprocessed_array(security)),
    #("responses", json.object(responses)),
  ])
}

pub fn openapi() -> String {
  let paths =
    list.map(routes(), fn(route) {
      #(
        "/" <> route.segment <> "/{value}",
        json.object([
          #(
            string.lowercase(http.method_to_string(route.method)),
            operation(route),
          ),
        ]),
      )
    })
  json.object([
    #("openapi", json.string("3.1.1")),
    #(
      "info",
      json.object([
        #("title", json.string("Positive integer API")),
        #("version", json.string("0.1.0")),
      ]),
    ),
    #("paths", json.object(paths)),
    #(
      "components",
      json.object([
        #(
          "securitySchemes",
          json.object([
            #(
              bearer_scheme,
              json.object([
                #("type", json.string("http")),
                #("scheme", json.string("bearer")),
              ]),
            ),
          ]),
        ),
      ]),
    ),
  ])
  |> json.to_string
}
