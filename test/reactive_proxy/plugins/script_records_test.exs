defmodule ReactiveProxy.Plugins.ScriptRecordsTest do
  @moduledoc """
  A record script (046 3c): a Script step that defines a top-level
  `each(record)` is called once per element of a top-level JSON array. Its
  top-level code runs once, before the first record; what `each` returns
  is written JSON-encoded as the output element, `nil` drops the element,
  and the output is a JSON array. The held path and the streamed path give
  the same bytes.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Plugins.Script

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "records",
    step: 0,
    phase: :response_body,
    content_type: "application/json"
  }

  defp settings(source, extra \\ %{}),
    do: Map.merge(%{"direction" => "response", "language" => "lua", "source" => source}, extra)

  defp init!(source, extra \\ %{}) do
    assert {:ok, opts} = Script.init(settings(source, extra))
    opts
  end

  @each """
  local tag = "seen"
  function each(record)
    if record.drop then return nil end
    return obj("id", record.Id, "tag", tag)
  end
  """

  describe "recognising a record script" do
    test "a top-level each makes the step a record script" do
      assert init!(@each).records
      refute init!("return res.body").records
      refute init!("local function each(r) return r end return res.body").records
    end

    test "a record script that names pipeline.call is refused" do
      source = ~s{function each(r) pipeline.call("x") return r end}
      assert {:error, [message]} = Script.init(settings(source))
      assert message =~ "each"
      assert message =~ "pipeline.call"
    end

    test "it streams on its own body; anything else holds, saying why" do
      assert Script.streams?(init!(@each)) == true

      assert {:holds, "not a record script"} = Script.streams?(init!("return res.body"))

      assert {:holds, "reads the whole body"} =
               Script.streams?(init!("local n = #res.body\n" <> @each))

      assert {:holds, "writes elsewhere than its body"} =
               Script.streams?(init!(@each, %{"target" => %{"in" => "vars", "name" => "v"}}))
    end
  end

  describe "on a held body" do
    test "maps each element, nil dropping it, the setup run once" do
      source = """
      local calls = 0
      local setups = (setups or 0) + 1
      function each(record)
        calls = calls + 1
        if record.drop then return nil end
        return obj("id", record.Id, "calls", calls, "setups", setups)
      end
      """

      body = ~s([{"Id":1},{"Id":2,"drop":true},{"Id":3}])
      assert {:ok, out, summary} = Script.run(body, init!(source), @context)

      assert Jason.decode!(out) == [
               %{"id" => 1, "calls" => 1, "setups" => 1},
               %{"id" => 3, "calls" => 3, "setups" => 1}
             ]

      assert %{records: 3, dropped: 1} = summary
    end

    test "an empty array maps to an empty array" do
      assert {:ok, "[]", %{records: 0}} = Script.run("[]", init!(@each), @context)
    end

    test "a body that is not an array is skipped" do
      assert {:skip, :each_not_an_array} = Script.run(~s({"Id":1}), init!(@each), @context)
      assert {:skip, :not_json} = Script.run("nope", init!(@each), @context)
    end

    test "a script error in a record fails the step with its line" do
      source = "function each(r)\n  return r.missing.field\nend"
      assert {:error, :script_error, message} = Script.run(~s([{}]), init!(source), @context)
      assert message =~ "line 2"
    end

    test "the output is JSON: application/json unless the message already says JSON" do
      text_context = %{@context | content_type: "text/plain"}

      assert {:ok, _out, _summary, %{content_type: "application/json"}} =
               Script.run(~s([{"Id":1}]), init!(@each), text_context)

      assert {:ok, _out, _summary} = Script.run(~s([{"Id":1}]), init!(@each), @context)
    end
  end

  describe "streamed" do
    defp stream_run(opts, pieces) do
      {:ok, first, state} = Script.stream_init(opts, @context)

      Enum.reduce_while(pieces, {[first], state}, fn piece, {out, state} ->
        case Script.stream_chunk(piece, state) do
          {:ok, more, state} -> {:cont, {[out, more], state}}
          {:error, type, message} -> {:halt, {:error, type, message}}
        end
      end)
      |> case do
        {:error, _type, _message} = error ->
          error

        {out, state} ->
          case Script.stream_finish(state) do
            {:ok, last, summary} -> {:ok, IO.iodata_to_binary([out, last]), summary}
            {:error, _type, _message} = error -> error
          end
      end
    end

    test "gives the held path's bytes, however the body is cut" do
      body = ~s( [ {"Id":1} , {"Id":2,"drop":true} , {"Id":"x]"} ] )
      opts = init!(@each)
      {:ok, whole, %{records: 3, dropped: 1}} = Script.run(body, opts, @context)

      n = byte_size(body)

      for i <- 0..n//4, j <- i..n//7 do
        pieces = [
          binary_part(body, 0, i),
          binary_part(body, i, j - i),
          binary_part(body, j, n - j)
        ]

        assert {:ok, ^whole, %{records: 3, dropped: 1}} = stream_run(opts, pieces),
               inspect(pieces)
      end
    end

    test "a body that is not an array goes on as it came, without a worker" do
      assert {:ok, ~s( {"Id":1} ), %{skipped: "each_not_an_array"}} =
               stream_run(init!(@each), [" ", ~s({"Id":1} )])
    end

    test "an error in a record after others went out fails the step" do
      source = "function each(r)\n  if r.bad then return r.a.b end\n  return r\nend"

      assert {:error, :script_error, message} =
               stream_run(init!(source), [~s([{"ok":1},), ~s({"bad":true}])])

      assert message =~ "line 2"
    end

    test "the worker is gone after the body" do
      {:ok, _first, state} = Script.stream_init(init!(@each), @context)
      # The comma completes the first element: the worker starts for it.
      {:ok, _out, state} = Script.stream_chunk(~s([{"Id":1},), state)
      worker = state.worker.worker
      ref = Process.monitor(worker)
      {:ok, _out, state} = Script.stream_chunk(~s({"Id":2}]), state)
      assert {:ok, "]", %{records: 2}} = Script.stream_finish(state)
      assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, 1_000
    end
  end

  describe "an XML body" do
    @xml_context %{@context | content_type: "application/xml"}

    @xml_each """
    function each(order)
      if xml.attr(order, "skip") then return nil end
      if order.name == "raw" then return "<raw/>" end
      return xml.element("o", obj("id", xml.attr(order, "id")), { xml.text(order) })
    end
    """

    @orders """
    <?xml version="1.0"?>
    <orders xmlns:x="urn:x" n="4">
      <order id="1">one</order>
      <!-- kept -->
      <x:order id="2" skip="yes"/>
      <order id="3"><![CDATA[a<b]]></order>
      <raw/>
    </orders>
    """

    # The dropped record's place keeps the whitespace around it.
    @mapped ~s(<?xml version="1.0"?>\n<orders xmlns:x="urn:x" n="4">\n) <>
              ~s(  <o id="1">one</o>\n  <!-- kept -->\n  \n) <>
              ~s(  <o id="3">a&lt;b</o>\n  <raw/>\n</orders>\n)

    test "maps the root's children, nil dropping one, the rest as it came" do
      assert {:ok, out, %{records: 4, dropped: 1}} =
               Script.run(@orders, init!(@xml_each), @xml_context)

      assert out == @mapped
    end

    test "streamed gives the held path's bytes, however the body is cut" do
      opts = init!(@xml_each)
      {:ok, whole, _summary} = Script.run(@orders, opts, @xml_context)
      n = byte_size(@orders)

      for i <- 0..n//5, j <- i..n//9 do
        pieces = [
          binary_part(@orders, 0, i),
          binary_part(@orders, i, j - i),
          binary_part(@orders, j, n - j)
        ]

        assert {:ok, ^whole, %{records: 4, dropped: 1}} = stream_run(opts, pieces),
               inspect(pieces)
      end
    end

    test "the output is XML: application/xml unless the message already says XML" do
      text_context = %{@context | content_type: "text/plain"}

      assert {:ok, _out, _summary, %{content_type: "application/xml"}} =
               Script.run("<a><b/></a>", init!(@xml_each), text_context)
    end

    test "each must return an element, a string or nil" do
      source = "function each(r) return 42 end"
      assert {:error, _type, message} = Script.run("<a><b/></a>", init!(source), @xml_context)
      assert message =~ "XML cannot hold"
    end

    test "a record that is not well-formed: held skips, streamed fails" do
      body = "<a><b></c></a>"
      assert {:skip, :not_xml} = Script.run(body, init!(@xml_each), @xml_context)
      assert {:error, :malformed_body, message} = stream_run(init!(@xml_each), [body])
      assert message =~ "XML document"
    end
  end
end
