import application/save_positive
import gleam/erlang/process
import gleam/http/request
import gleam/int
import gleam/io
import mist
import transport/routes
import transport/socket
import wisp
import wisp/wisp_mist

pub fn main() -> Nil {
  save_positive.start()
  let spec = routes.openapi()
  let http_handler =
    wisp_mist.handler(
      fn(req) { routes.handle(req, spec) },
      wisp.random_string(64),
    )
  let handler = fn(req) {
    case request.path_segments(req) {
      ["ws"] -> socket.handle(req)
      _ -> http_handler(req)
    }
  }
  let assert Ok(_) =
    handler
    |> mist.new
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) {
      io.println("Listening on http://127.0.0.1:" <> int.to_string(port))
    })
    |> mist.start
  process.sleep_forever()
}
