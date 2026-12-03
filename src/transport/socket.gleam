import application/save_positive
import gleam/erlang/process
import gleam/int
import gleam/option.{Some}
import mist

type Tick {
  AuthDeadline
  CheckSession
}

type Socket {
  Waiting(tick: process.Subject(Tick))
  Ready(token: String, expected: Int, tick: process.Subject(Tick))
}

pub fn handle(req) {
  mist.websocket(
    req,
    handler: fn(state, msg, conn) {
      case state, msg {
        _, mist.Closed | _, mist.Shutdown -> mist.stop()
        Waiting(_), mist.Custom(AuthDeadline) -> mist.stop()
        Waiting(tick), mist.Text("auth " <> token) -> {
          case save_positive.role(token) {
            Ok(save_positive.Writer) -> {
              let _ = process.send_after(tick, 100, CheckSession)
              acknowledge(conn, "ready", Ready(token, 1, tick))
            }
            _ -> mist.stop()
          }
        }
        Waiting(_), _ -> mist.stop()
        Ready(token, _, tick), mist.Custom(CheckSession) -> {
          case save_positive.role(token) {
            Ok(save_positive.Writer) -> {
              let _ = process.send_after(tick, 100, CheckSession)
              mist.continue(state)
            }
            _ -> mist.stop()
          }
        }
        Ready(token, expected, tick), mist.Text("seq " <> raw) -> {
          case save_positive.role(token), int.parse(raw) {
            Ok(save_positive.Writer), Ok(found) if found == expected ->
              acknowledge(
                conn,
                "accepted:" <> int.to_string(expected),
                Ready(token, expected + 1, tick),
              )
            Ok(save_positive.Writer), _ -> mist.continue(state)
            _, _ -> mist.stop()
          }
        }
        Ready(_, _, _), _ -> mist.continue(state)
      }
    },
    on_init: fn(_) {
      let tick = process.new_subject()
      let _ = process.send_after(tick, 5000, AuthDeadline)
      #(Waiting(tick), Some(process.select(process.new_selector(), tick)))
    },
    on_close: fn(_) { Nil },
  )
}

fn acknowledge(conn, text: String, state: Socket) {
  case mist.send_text_frame(conn, text) {
    Ok(_) -> mist.continue(state)
    Error(_) -> mist.stop()
  }
}
