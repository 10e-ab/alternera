defmodule ReactiveProxy.Proxy.TraceContextTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.TraceContext

  @valid "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
  @trace_uuid "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"

  describe "parse_traceparent/1" do
    test "a valid version-00 value" do
      assert TraceContext.parse_traceparent([{"traceparent", @valid}]) ==
               {:ok, %{trace_id: @trace_uuid, parent_id: "00f067aa0ba902b7", flags: 1}}
    end

    test "surrounding whitespace is the field's, not the value's" do
      assert {:ok, %{trace_id: @trace_uuid}} =
               TraceContext.parse_traceparent([{"traceparent", " " <> @valid <> "\t"}])
    end

    test "the field among others" do
      headers = [{"host", "example.com"}, {"traceparent", @valid}, {"accept", "*/*"}]
      assert {:ok, %{flags: 1}} = TraceContext.parse_traceparent(headers)
    end

    test "no field" do
      assert TraceContext.parse_traceparent([{"host", "example.com"}]) == :none
      assert TraceContext.parse_traceparent([]) == :none
    end

    test "two fields are not adopted" do
      assert TraceContext.parse_traceparent([{"traceparent", @valid}, {"traceparent", @valid}]) ==
               {:invalid, :multiple}
    end

    test "version ff" do
      assert {:invalid, _} =
               parse("ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
    end

    test "uppercase hex" do
      assert {:invalid, _} =
               parse("00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01")

      assert {:invalid, _} =
               parse("00-4bf92f3577b34da6a3ce929d0e0e4736-00F067AA0BA902B7-01")

      assert {:invalid, _} = parse("0A-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
    end

    test "an all-zero trace-id or parent-id" do
      assert {:invalid, _} =
               parse("00-00000000000000000000000000000000-00f067aa0ba902b7-01")

      assert {:invalid, _} =
               parse("00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01")
    end

    test "version 00 must be exactly 55 characters" do
      assert {:invalid, _} = parse(String.slice(@valid, 0, 54))
      assert {:invalid, _} = parse(@valid <> "0")
      assert {:invalid, _} = parse(@valid <> "-extra")
    end

    test "characters that are not hex, or misplaced dashes" do
      assert {:invalid, _} =
               parse("00-4bf92f3577b34da6a3ce929d0e0e473g-00f067aa0ba902b7-01")

      assert {:invalid, _} =
               parse("00_4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")

      assert {:invalid, _} = parse("")
      assert {:invalid, _} = parse("garbage")
    end

    test "a higher version is parsed by its first 55 characters" do
      later = "01-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-03"

      assert {:ok, %{trace_id: @trace_uuid, flags: 3}} = parse(later)
      assert {:ok, %{trace_id: @trace_uuid}} = parse(later <> "-what-comes-next")
      assert {:invalid, _} = parse(later <> "x")
    end
  end

  describe "tracestate/1" do
    test "the fields' values joined, or nil" do
      assert TraceContext.tracestate([{"tracestate", "a=1"}]) == "a=1"

      assert TraceContext.tracestate([{"tracestate", "a=1"}, {"x", "y"}, {"tracestate", "b=2"}]) ==
               "a=1,b=2"

      assert TraceContext.tracestate([{"host", "h"}]) == nil
    end
  end

  describe "to_hex/1 and from_input/1" do
    test "to_hex is 32 lowercase hex" do
      assert TraceContext.to_hex(@trace_uuid) == "4bf92f3577b34da6a3ce929d0e0e4736"
      assert TraceContext.to_hex(String.upcase(@trace_uuid)) == "4bf92f3577b34da6a3ce929d0e0e4736"
    end

    test "from_input takes 32 hex, a dashed uuid or a whole traceparent" do
      assert TraceContext.from_input("4bf92f3577b34da6a3ce929d0e0e4736") == {:ok, @trace_uuid}
      assert TraceContext.from_input("4BF92F3577B34DA6A3CE929D0E0E4736") == {:ok, @trace_uuid}
      assert TraceContext.from_input(@trace_uuid) == {:ok, @trace_uuid}
      assert TraceContext.from_input(" " <> @trace_uuid <> " ") == {:ok, @trace_uuid}
      assert TraceContext.from_input(@valid) == {:ok, @trace_uuid}
    end

    test "from_input refuses anything else" do
      assert TraceContext.from_input("") == :error
      assert TraceContext.from_input("not-a-trace") == :error
      assert TraceContext.from_input("4bf92f35") == :error
      assert TraceContext.from_input(nil) == :error
    end
  end

  describe "traceparent/3" do
    test "the trace, the call's id as the parent-id, the flags" do
      call_id = "0192f3a1-0000-7000-8000-00f067aa0ba9"

      assert TraceContext.traceparent(@trace_uuid, call_id, 1) ==
               "00-4bf92f3577b34da6a3ce929d0e0e4736-800000f067aa0ba9-01"
    end

    test "what it builds parses back" do
      call_id = Uniq.UUID.uuid7()
      value = TraceContext.traceparent(@trace_uuid, call_id, 1)

      assert {:ok, %{trace_id: @trace_uuid, flags: 1, parent_id: parent_id}} = parse(value)
      assert parent_id == call_id |> TraceContext.to_hex() |> binary_part(16, 16)
    end

    test "an id whose last 8 bytes are zero is refused" do
      assert_raise ArgumentError, fn ->
        TraceContext.traceparent(@trace_uuid, "0192f3a1-0000-7000-0000-000000000000", 1)
      end
    end
  end

  describe "effective/1" do
    test "the stored trace, else the exchange's own id" do
      id = Uniq.UUID.uuid7()
      assert TraceContext.effective(%{id: id, trace_id: @trace_uuid}) == @trace_uuid
      assert TraceContext.effective(%{id: id, trace_id: nil}) == id
      assert TraceContext.effective(%{id: id}) == id
    end
  end

  defp parse(value), do: TraceContext.parse_traceparent([{"traceparent", value}])
end
