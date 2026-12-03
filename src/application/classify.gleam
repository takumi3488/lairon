import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/result

pub fn positive(value: Int) -> Result(Bool, Nil) {
  value
  |> classify
  |> decode.run(decode.bool)
  |> result.replace_error(Nil)
}

@external(erlang, "cure_abi", "classify")
fn classify(value: Int) -> Dynamic
