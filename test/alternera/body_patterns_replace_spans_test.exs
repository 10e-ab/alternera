defmodule Alternera.BodyPatternsReplaceSpansTest do
  @moduledoc """
  What `replace_spans/3` leaves of a body, when the matches of several
  patterns touch or overlap: nothing of any match but the key of one.
  """
  use ExUnit.Case, async: true

  alias Alternera.BodyPatterns
  alias Alternera.DataRedactor
  alias Alternera.DataRedactor.Scope

  defp replace(body, patterns) do
    {:ok, spans} = BodyPatterns.spans(body, BodyPatterns.compile_all(patterns, "bad"))
    BodyPatterns.replace_spans(body, spans, "[X]")
  end

  for {name, body, patterns, expected} <- [
        {"matches that touch are each replaced", "4111&pin=1234!", ["\\d{4}(?=&)", "&pin=\\d+"],
         "[X]&pin=[X]!"},
        {"matches that overlap are replaced whole", "a 4111&pin=1234!",
         ["\\d{4}&pin", "&pin=\\d+"], "a [X]!"},
        {"a match inside another's value leaves the key", ~s({"pin": "1234"}),
         [~s("pin":\\s*"[^"]*"), "\\d+"], ~s({"pin": "[X]"})},
        {"a match inside another's key takes the key too", ~s(4111=1234;), ["\\d+=\\d+", "4111"],
         "[X];"},
        {"the same match of two patterns keeps the key", "pin=1234", ["pin=\\d+", "pin=\\d{4}"],
         "pin=[X]"}
      ] do
    test name do
      assert replace(unquote(body), unquote(patterns)) == unquote(expected)
    end
  end

  test "a redacted prefix keeps no part of a match that touches another" do
    scope = %Scope{tenant_id: nil, request_body: ["\\d{16}", "&pin=\\d+"]}
    window = "4111111111111111&pin=1234" <> String.duplicate("x", 40)

    assert DataRedactor.redact_prefix(window, 30, scope, :request) ==
             "[REDACTED]&pin=[REDACTED]xxxxx"

    # A pattern that reads to the end of a long line gets through the window.
    scope = %Scope{tenant_id: nil, request_body: ["<pin>.*</pin>"]}
    long = String.duplicate("x", 65_536)

    assert DataRedactor.redact_prefix("<pin>1</pin>" <> long <> long, 65_536, scope, :request) =~
             ~r/\A\[REDACTED\]x+\z/

    scope = %Scope{tenant_id: nil, request_body: ["\\d{16}", "&pin=\\d+"]}

    # The cut is inside the second match, and then inside the first.
    assert DataRedactor.redact_prefix(window, 19, scope, :request) == "[REDACTED]&pin=[REDACTED]"
    assert DataRedactor.redact_prefix(window, 5, scope, :request) == "[REDACTED]"
  end
end
