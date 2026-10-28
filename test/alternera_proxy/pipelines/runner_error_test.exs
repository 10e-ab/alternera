defmodule AlterneraProxy.Pipelines.RunnerErrorTest do
  @moduledoc """
  `Runner.Error.types/0` is the one list of the error types the proxy
  itself raises; the catalogue, the MCP tool descriptions and the user
  guide read it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner.Error

  test "types/0 lists the built-in types once, each a valid slug with a description" do
    types = Enum.map(Error.types(), & &1.type)

    assert types == Enum.uniq(types)
    assert Enum.all?(types, &Error.valid_type?/1)
    assert Enum.all?(Error.types(), &(is_binary(&1.description) and &1.description != ""))

    for type <- ~w(timeout deadline script_error crashed invalid_result write_refused
                   not_found depth_exceeded failed connection tls unavailable
                   body_too_large body_unavailable) do
      assert type in types, type
    end
  end

  test "an upstream type says it comes from the upstream" do
    by_type = Map.new(Error.types(), &{&1.type, &1})
    assert by_type["connection"].source == "upstream"
    assert by_type["tls"].source == "upstream"
    assert by_type["unavailable"].source == "upstream"
    assert by_type["script_error"].source == "step"
    # A timeout is both: a step over its time, or no response head in time.
    assert by_type["timeout"].source == "step or upstream"
  end
end
