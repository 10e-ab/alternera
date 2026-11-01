//// The language of My Script. A script has one instruction per line, and a
//// line that starts with `#` is a comment:
////
////     upper
////     prefix "hello "
////     replace "a" "b"
////     count "visits" "total"
////     call "other pipeline"
////
//// `call` starts from the body the step got, so it comes first in a script
//// that edits the body.

import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub type Op {
  Upper
  Lower
  Trim
  Prefix(String)
  Suffix(String)
  Replace(String, String)
  Count(store: String, key: String)
  Call(pipeline: String)
}

/// The instructions of a script, or the first line that is not one.
pub fn parse(source: String) -> Result(List(Op), String) {
  source
  |> string.split("\n")
  |> list.index_map(fn(line, index) { #(index + 1, string.trim(line)) })
  |> list.filter(fn(line) { line.1 != "" && !string.starts_with(line.1, "#") })
  |> list.try_map(fn(line) {
    parse_line(line.1)
    |> result.map_error(fn(why) {
      "line " <> int.to_string(line.0) <> ": " <> why
    })
  })
}

fn parse_line(line: String) -> Result(Op, String) {
  case string.split(line, "\"") {
    ["upper"] -> Ok(Upper)
    ["lower"] -> Ok(Lower)
    ["trim"] -> Ok(Trim)
    ["prefix ", text, ""] -> Ok(Prefix(text))
    ["suffix ", text, ""] -> Ok(Suffix(text))
    ["replace ", from, " ", to, ""] -> Ok(Replace(from, to))
    ["count ", store, " ", key, ""] -> Ok(Count(store, key))
    ["call ", pipeline, ""] -> Ok(Call(pipeline))
    _ -> Error("not an instruction: " <> line)
  }
}

/// An instruction that needs only the body, on the body. The others are the
/// proxy's to run: they come back as they went in.
pub fn apply_op(op: Op, body: String) -> String {
  case op {
    Upper -> string.uppercase(body)
    Lower -> string.lowercase(body)
    Trim -> string.trim(body)
    Prefix(text) -> text <> body
    Suffix(text) -> body <> text
    Replace(from, to) -> string.replace(body, from, to)
    Count(..) | Call(..) -> body
  }
}

/// The stores a script writes.
pub fn stores(ops: List(Op)) -> List(String) {
  list.filter_map(ops, fn(op) {
    case op {
      Count(store, _) -> Ok(store)
      _ -> Error(Nil)
    }
  })
  |> list.unique
}

/// The pipelines a script calls.
pub fn pipelines(ops: List(Op)) -> List(String) {
  list.filter_map(ops, fn(op) {
    case op {
      Call(pipeline) -> Ok(pipeline)
      _ -> Error(Nil)
    }
  })
  |> list.unique
}
