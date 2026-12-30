defmodule Alternera.LogSafeTest do
  use ExUnit.Case, async: true

  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Turn
  alias Alternera.LogSafe
  alias Alternera.Proxy.IntrospectionCache
  alias Alternera.Proxy.Streaming.H2ConnectionHolder

  doctest LogSafe

  @secret "s3cret-value"

  test "a URL is named without its query string or fragment" do
    assert LogSafe.url("https://a.example/cb#token=#{@secret}") == "https://a.example/cb?…"
    assert LogSafe.url(nil) == "-"
  end

  test "a stacktrace names each call by its arity" do
    stack = [
      {String, :upcase, [@secret, :bad], [file: ~c"x.ex", line: 1]},
      {Enum, :map, 2, []}
    ]

    text = LogSafe.stacktrace(stack)
    assert text =~ "String.upcase/2"
    assert text =~ "Enum.map/2"
    refute text =~ @secret

    crash = LogSafe.crash(:error, :function_clause, stack)
    assert crash =~ "FunctionClauseError"
    refute crash =~ @secret
  end

  describe "a crash report" do
    # What OTP hands `format_status/1` when the server crashes on `message`.
    defp report(module, state, message) do
      status =
        module.format_status(%{
          state: state,
          message: message,
          log: [message],
          reason: {:function_clause, [{module, :f, [message], []}]}
        })

      inspect(status, limit: :infinity, printable_limit: :infinity)
    end

    test "of a conversation has no key" do
      shown = report(ConversationServer, %{plaintext: @secret, turn: nil}, {:x, @secret})
      assert shown =~ "turn: nil"
      refute shown =~ @secret
    end

    test "of an assistant turn has neither its spec nor its output" do
      state = %{spec: %{key: @secret}, buffer: @secret, text: [@secret], label: "turn 1"}
      shown = report(Turn, state, {:port, {:data, @secret}})
      assert shown =~ "turn 1"
      refute shown =~ @secret
    end

    test "of the introspection cache has no token and no issuer" do
      state = %{calls: %{k: {make_ref(), [], %{secret: @secret}}}, refs: %{}, in_flight: %{i: 1}}

      shown =
        report(
          IntrospectionCache,
          state,
          {:"$gen_call", {self(), make_ref()}, {:introspect, %{}, @secret, "k"}}
        )

      assert shown =~ ":introspect"
      refute shown =~ @secret
    end

    test "of an HTTP/2 holder says which connection, not what it carried" do
      state = %{
        host: "up.example",
        streams: %{1 => %{pending: @secret}},
        codec: %{table: [{"authorization", @secret}]},
        out: [@secret]
      }

      shown = report(H2ConnectionHolder, state, {:ssl, :socket, @secret})
      assert shown =~ "up.example"
      assert shown =~ "open_streams: 1"
      refute shown =~ @secret
    end
  end
end
