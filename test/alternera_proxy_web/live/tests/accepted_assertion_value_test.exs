defmodule AlterneraProxyWeb.Tests.AcceptedAssertionValueTest do
  @moduledoc """
  Accepting an execution's actual value into an assertion must not corrupt the
  assertion. Storing a decoded JSON document there made every later evaluation
  raise `ArgumentError` inside `Jason.decode/1` (a map is not iodata), which
  crashed mock execution — the accept action broke the very assertion it was
  meant to repair.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.AssertionHelpers

  test "a JSON object stays the raw string" do
    body = ~s({"referencedObject":[{"source":"3DSpace"}]})

    assert AssertionHelpers.accepted_assertion_value(body) == body
  end

  test "a JSON array stays the raw string" do
    body = ~s([{"id":1}])

    assert AssertionHelpers.accepted_assertion_value(body) == body
  end

  test "a scalar is decoded so json_path_equals can compare it" do
    assert AssertionHelpers.accepted_assertion_value("42") == 42
    assert AssertionHelpers.accepted_assertion_value("true") == true
  end

  test "non-JSON text is kept verbatim" do
    assert AssertionHelpers.accepted_assertion_value("plain text") == "plain text"
  end

  test "a non-binary value passes through untouched" do
    assert AssertionHelpers.accepted_assertion_value(%{"a" => 1}) == %{"a" => 1}
  end

  describe "reason_text/1" do
    # Three templates render an assertion's failure reason, and rows written
    # before the executor flattened map-shaped reasons still carry the map.
    # A map in HEEx raises, so every one of them goes through this.
    test "a map reason is reduced to its message" do
      reason = %{
        "reason" => "Request body JSON does not match expected JSON",
        "expected" => "a",
        "actual" => "b"
      }

      assert AssertionHelpers.reason_text(reason) ==
               "Request body JSON does not match expected JSON"
    end

    test "atom keys work too" do
      assert AssertionHelpers.reason_text(%{reason: "boom"}) == "boom"
    end

    test "a map with no message is at least printable" do
      assert AssertionHelpers.reason_text(%{"other" => 1}) =~ "other"
    end

    test "a string is passed through and nil stays nil" do
      assert AssertionHelpers.reason_text("plain") == "plain"
      assert AssertionHelpers.reason_text(nil) == nil
    end
  end
end
