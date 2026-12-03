defmodule Alternera.Proxy.ControlHeadersTest do
  @moduledoc """
  The `alternera-*` control-header family: a client's `alternera-test-*` and
  label headers are in it, the proxy's and its plugins' own headers under the
  same prefix are not, and every site that reads the family agrees.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.ControlHeaders
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Testing.TestFromExchange

  doctest ControlHeaders

  test "a client's test and label headers are control headers, in any case" do
    for name <- ~w(alternera-test-id ALTERNERA-TEST-CREATE Alternera-Test-Seq alternera-flow) do
      assert ControlHeaders.control?(name), name
      assert TestHook.control_header_key?(name), name
      assert TestFromExchange.reserved_header?(name), name
    end
  end

  test "the proxy's own headers under the prefix are not, in any case" do
    for name <- ControlHeaders.own() ++ Enum.map(ControlHeaders.own(), &String.upcase/1) do
      refute ControlHeaders.control?(name), name
      refute TestHook.control_header_key?(name), name
      refute TestFromExchange.reserved_header?(name), name
    end
  end

  test "the depth header is one of the own headers" do
    assert ForwardCall.depth_header() in ControlHeaders.own()
  end

  test "headers outside the prefix are not control headers" do
    for name <- ["accept", "x-alternera-test-id", "", :accept, nil, 42] do
      refute ControlHeaders.control?(name), inspect(name)
    end
  end
end
