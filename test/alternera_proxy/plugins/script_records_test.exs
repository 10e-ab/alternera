defmodule AlterneraProxy.Plugins.ScriptRecordsTest do
  @moduledoc """
  A record script (046 3c): a Script step that defines a top-level
  `each(record)` is called once per element of a top-level JSON array. Its
  top-level code runs once, before the first record; what `each` returns
  is written JSON-encoded as the output element, `nil` drops the element,
  and the output is a JSON array. The held path and the streamed path give
  the same bytes.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.Plugins.Script.JsonPathSeek
  alias AlterneraProxy.Plugins.Script.Lua
  alias AlterneraProxy.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "records",
    step: 0,
    phase: :response_body,
    content_type: "application/json"
  }

  # `"records_at"` in `extra` is written as the script's stream line.
  defp settings(source, extra \\ %{}) do
    {from, extra} = Map.pop(extra, "records_at")
    source = if from, do: ~s(stream { from = "#{from}" }\n) <> source, else: source
    Map.merge(%{"direction" => "response", "language" => "lua", "source" => source}, extra)
  end

  defp init!(source, extra \\ %{}) do
    assert {:ok, opts} = ScriptStep.init(settings(source, extra))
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

    test "it streams on its own body; a Full body script holds, saying why" do
      assert Plugin.streams(Script, init!(@each)) == true

      assert {:holds, "Full body mode: the script runs on the whole body"} =
               Plugin.streams(Script, init!("return res.body"))
    end

    test "a Stream script that reads its whole body or writes elsewhere is refused" do
      assert {:error, [message]} = Script.init(settings("local n = #res.body\n" <> @each))
      assert message =~ "reads res.body"

      assert {:error, [message]} = Script.init(settings("local r = res\n" <> @each))
      assert message =~ "cannot follow"

      assert {:error, [message]} =
               Script.init(settings(@each, %{"target" => %{"in" => "vars", "name" => "v"}}))

      assert message =~ "writes somewhere other than its body"

      # The same script in Full body mode is no stream: not refused for it.
      assert {:error, [message]} =
               Script.init(settings("local n = #res.body\n" <> @each, %{"mode" => "full_body"}))

      assert message =~ "Full body mode but defines each"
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
      assert {:ok, out, summary} = ScriptStep.run(body, init!(source), @context)

      assert Jason.decode!(out) == [
               %{"id" => 1, "calls" => 1, "setups" => 1},
               %{"id" => 3, "calls" => 3, "setups" => 1}
             ]

      assert %{records: 3, dropped: 1} = summary
    end

    test "the state goes back to the one after setup every records_per_reset records" do
      # As the record worker does on a streamed body: the tables a call
      # leaves are let go, so a large held body's records do not pile up.
      source = """
      local calls = 0
      function each(record)
        calls = calls + 1
        return calls
      end
      """

      every = Lua.records_per_reset()
      body = "[" <> Enum.map_join(1..(every + 2), ",", fn _ -> "{}" end) <> "]"
      assert {:ok, out, %{records: records}} = ScriptStep.run(body, init!(source), @context)
      assert records == every + 2
      assert Enum.take(Jason.decode!(out), -3) == [every, 1, 2]
    end

    test "an element that is not JSON skips the step" do
      assert {:skip, :not_json} = ScriptStep.run(~s([{"Id":1},{"Id":]), init!(@each), @context)
    end

    test "an empty array maps to an empty array" do
      assert {:ok, "[]", %{records: 0}} = ScriptStep.run("[]", init!(@each), @context)
    end

    test "a body that is not an array is skipped" do
      assert {:skip, :each_not_an_array} = ScriptStep.run(~s({"Id":1}), init!(@each), @context)
      assert {:skip, :not_json} = ScriptStep.run("nope", init!(@each), @context)
    end

    test "a script error in a record fails the step with its line" do
      source = "function each(r)\n  return r.missing.field\nend"
      assert {:error, :script_error, message} = ScriptStep.run(~s([{}]), init!(source), @context)
      assert message =~ "line 2"
    end

    test "the output is JSON: application/json unless the message already says JSON" do
      text_context = %{@context | content_type: "text/plain"}

      assert {:ok, _out, _summary, %{content_type: "application/json"}} =
               ScriptStep.run(~s([{"Id":1}]), init!(@each), text_context)

      assert {:ok, _out, _summary} = ScriptStep.run(~s([{"Id":1}]), init!(@each), @context)
    end
  end

  describe "streamed" do
    defp stream_run(opts, pieces) do
      {:ok, first, state} = ScriptStep.stream_init(opts, @context)

      Enum.reduce_while(pieces, {[first], state}, fn piece, {out, state} ->
        case CallAdapter.stream_chunk(piece, state) do
          {:ok, more, state} -> {:cont, {[out, more], state}}
          {:error, type, message} -> {:halt, {:error, type, message}}
        end
      end)
      |> case do
        {:error, _type, _message} = error ->
          error

        {out, state} ->
          case CallAdapter.stream_finish(state) do
            {:ok, last, summary} -> {:ok, IO.iodata_to_binary([out, last]), summary}
            {:skip, last, reason} -> {:skip, IO.iodata_to_binary([out, last]), reason}
            {:error, _type, _message} = error -> error
          end
      end
    end

    test "gives the held path's bytes, however the body is cut" do
      body = ~s( [ {"Id":1} , {"Id":2,"drop":true} , {"Id":"x]"} ] )
      opts = init!(@each)
      {:ok, whole, %{records: 3, dropped: 1}} = ScriptStep.run(body, opts, @context)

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

    # The step is skipped, for the held path's reason.
    test "a body that is not an array goes on as it came, without a worker" do
      assert {:skip, ~s( {"Id":1} ), :each_not_an_array} =
               stream_run(init!(@each), [" ", ~s({"Id":1} )])

      assert {:skip, :each_not_an_array} = ScriptStep.run(~s( {"Id":1} ), init!(@each), @context)
    end

    test "an error in a record after others went out fails the step" do
      source = "function each(r)\n  if r.bad then return r.a.b end\n  return r\nend"

      assert {:error, :script_error, message} =
               stream_run(init!(source), [~s([{"ok":1},), ~s({"bad":true}])])

      assert message =~ "line 2"
    end

    test "the worker is gone after the body" do
      {:ok, _first, state} = ScriptStep.stream_init(init!(@each), @context)
      # The comma completes the first element: the worker starts for it.
      {:ok, _out, state} = CallAdapter.stream_chunk(~s([{"Id":1},), state)
      worker = worker_of(state)
      ref = Process.monitor(worker)
      {:ok, _out, state} = CallAdapter.stream_chunk(~s({"Id":2}]), state)
      assert {:ok, "]", %{records: 2}} = CallAdapter.stream_finish(state)
      assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, 1_000
    end

    # A stream that ends before its finish (the client went away, a later
    # step failed) stops the worker at once, not at its idle timeout.
    test "an aborted stream stops the worker" do
      {:ok, _first, state} = ScriptStep.stream_init(init!(@each), @context)
      {:ok, _out, state} = CallAdapter.stream_chunk(~s([{"Id":1},), state)
      worker = worker_of(state)
      ref = Process.monitor(worker)
      assert :ok = CallAdapter.stream_abort("client_closed", state)
      assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, 1_000
    end

    defp worker_of({_filter, state}), do: state.worker.worker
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
               ScriptStep.run(@orders, init!(@xml_each), @xml_context)

      assert out == @mapped
    end

    test "streamed gives the held path's bytes, however the body is cut" do
      opts = init!(@xml_each)
      {:ok, whole, _summary} = ScriptStep.run(@orders, opts, @xml_context)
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
               ScriptStep.run("<a><b/></a>", init!(@xml_each), text_context)
    end

    test "each must return an element, a string or nil" do
      source = "function each(r) return 42 end"
      assert {:error, _type, message} = ScriptStep.run("<a><b/></a>", init!(source), @xml_context)
      assert message =~ "XML cannot hold"
    end

    test "a record that is not well-formed: held skips, streamed fails" do
      body = "<a><b></c></a>"
      assert {:skip, :not_xml} = ScriptStep.run(body, init!(@xml_each), @xml_context)
      assert {:error, :malformed_body, message} = stream_run(init!(@xml_each), [body])
      assert message =~ "XML document"
    end
  end

  describe "records_at: an array inside the body" do
    @wrapped ~s({ "meta" : {"customers":[9]}, "cust\\u006fmers": [ {"Id":1}, {"Id":2,"drop":true}, {"Id":"x]}"} ] , "total": 3 })

    test "accepts JSONPath and jq spellings; an index is refused" do
      for path <- ["$.customers", "customers", ".customers[]", "$.customers[*]"] do
        assert init!(@each, %{"records_at" => path}).records_at == ["customers"]
      end

      assert init!(@each, %{"records_at" => "$"}).records_at == []
      assert init!(@each).records_at == []
      assert {:error, [message]} = Script.init(settings(@each, %{"records_at" => "items[0]"}))
      assert message =~ "object keys only"

      assert {:error, [message]} = Script.init(settings(~s(stream { from = x }\n) <> @each))
      assert message =~ "literal string"

      assert {:error, [message]} =
               Script.init(settings(~s(stream { from = "rows" }\nreturn res.body)))

      assert message =~ "no function each"
    end

    test "without head and tail only the array goes out, in the objects on its way" do
      opts = init!(@each, %{"records_at" => "$.customers"})

      assert {:ok, out, %{records: 3, dropped: 1}} = ScriptStep.run(@wrapped, opts, @context)

      assert out == ~s({"customers":[{"id":1,"tag":"seen"},{"id":"x]}","tag":"seen"}]})
    end

    test "without tail the summary says keys after the array were left out" do
      opts = init!(@each, %{"records_at" => "$.customers"})

      assert {:ok, _out, %{keys_after_left_out: true}} = ScriptStep.run(@wrapped, opts, @context)
      assert {:ok, _out, %{keys_after_left_out: true}} = stream_run(opts, [@wrapped])

      # Nothing after the array: nothing left out.
      body = ~s({"n": 1, "customers": [{"Id":1}] })

      for {:ok, _out, summary} <- [ScriptStep.run(body, opts, @context), stream_run(opts, [body])] do
        refute Map.has_key?(summary, :keys_after_left_out)
      end
    end

    test "a deeper path follows the objects on the way" do
      opts = init!(@each, %{"records_at" => "data.items"})
      body = ~s({"data":{"n":[1,{"items":2}],"items":[{"Id":1}]},"items":[{"Id":5}]})

      assert {:ok, ~s({"data":{"items":[{"id":1,"tag":"seen"}]}}), _summary} =
               ScriptStep.run(body, opts, @context)
    end

    test "streamed gives the held path's bytes, however the body is cut" do
      opts = init!(@each, %{"records_at" => "$.customers"})
      {:ok, whole, %{records: 3, dropped: 1}} = ScriptStep.run(@wrapped, opts, @context)
      n = byte_size(@wrapped)

      for i <- 0..n//3, j <- i..n//5 do
        pieces = [
          binary_part(@wrapped, 0, i),
          binary_part(@wrapped, i, j - i),
          binary_part(@wrapped, j, n - j)
        ]

        assert {:ok, ^whole, %{records: 3, dropped: 1}} = stream_run(opts, pieces),
               inspect(pieces)
      end
    end

    test "a body without the array goes on as it came, held and streamed" do
      opts = init!(@each, %{"records_at" => "customers"})

      for body <- [~s({"other":[1]}), ~s({"customers":{"a":1}}), ~s([{"Id":1}]), "text"] do
        assert {:skip, :records_not_found} = ScriptStep.run(body, opts, @context)

        assert {:skip, ^body, :records_not_found} =
                 stream_run(opts, [
                   binary_part(body, 0, 3),
                   binary_part(body, 3, byte_size(body) - 3)
                 ])
      end
    end

    @hooks """
    local currency

    function head(b)
      currency = b.invoice_amount_currency
      return obj("invoice", b.invoice_number, "meta", b.meta)
    end

    function each(row)
      if row.drop then return nil end
      return obj("account", row.account, "currency", currency)
    end

    function tail(a, stats)
      return obj("total", a.total, "row_count", stats.records, "dropped", stats.dropped)
    end
    """

    @invoice ~s({"invoice_number":"98","invoice_amount_currency":"EUR","meta":{"a":[1]},) <>
               ~s("rows":[{"account":"1"},{"account":"2","drop":true},{"account":"3"}], "total": 3.5 } )

    @expected ~s({"invoice":"98","meta":{"a":[1]},"rows":[{"account":"1","currency":"EUR"},{"account":"3","currency":"EUR"}],"total":3.5,"row_count":3,"dropped":1})

    test "head and tail replace the keys around the array; held and streamed alike" do
      opts = init!(@hooks, %{"records_at" => "rows"})
      assert opts.hooks == ["head", "tail"]

      assert {:ok, @expected, %{records: 3, dropped: 1}} =
               ScriptStep.run(@invoice, opts, @context)

      n = byte_size(@invoice)

      for i <- 0..n//3, j <- i..n//7 do
        pieces = [
          binary_part(@invoice, 0, i),
          binary_part(@invoice, i, j - i),
          binary_part(@invoice, j, n - j)
        ]

        assert {:ok, @expected, %{records: 3, dropped: 1}} = stream_run(opts, pieces),
               inspect(pieces)
      end
    end

    test "nil from a hook leaves its keys out" do
      source = "function head(b) end\nfunction tail(a) return nil end\n" <> @each
      opts = init!(source, %{"records_at" => "customers"})
      body = ~s({ "x" : 1 , "customers":[{"Id":1}] , "y" : 2 })

      expected = ~s({"customers":[{"id":1,"tag":"seen"}]})
      assert {:ok, ^expected, _summary} = ScriptStep.run(body, opts, @context)
      assert {:ok, ^expected, _summary} = stream_run(opts, [body])
    end

    test "a deeper path keeps the objects on the way; the array key goes last in head" do
      source = """
      function head(b) return obj("data", obj("m", b.data.n * 2), "x", b.x) end
      function each(r) return r end
      function tail(a) return obj("data", obj("z", a.data.y), "t", a.t) end
      """

      opts = init!(source, %{"records_at" => "data.items"})
      body = ~s({"x":1,"data":{"n":7,"items":[{"i":1}],"y":"why"},"t":true})
      expected = ~s({"x":1,"data":{"m":14,"items":[{"i":1}],"z":"why"},"t":true})

      assert {:ok, ^expected, _summary} = ScriptStep.run(body, opts, @context)

      assert {:ok, ^expected, _summary} =
               stream_run(opts, [
                 binary_part(body, 0, 20),
                 binary_part(body, 20, byte_size(body) - 20)
               ])
    end

    test "what a hook set before the first record survives the worker's resets" do
      source = """
      local tag
      function head(b) tag = b.tag end
      function each(r) return obj("tag", tag) end
      """

      opts = init!(source, %{"records_at" => "rows"})
      rows = Enum.map_join(1..1_100, ",", fn _i -> "{}" end)
      body = ~s({"tag":"t","rows":[) <> rows <> "]}"

      assert {:ok, out, %{records: 1_100}} =
               stream_run(
                 opts,
                 for(<<chunk::binary-size(500) <- body>>, do: chunk) ++ [rest_of(body, 500)]
               )

      assert out |> Jason.decode!() |> Map.fetch!("rows") |> Enum.all?(&(&1 == %{"tag" => "t"}))
    end

    defp rest_of(body, size),
      do: binary_part(body, div(byte_size(body), size) * size, rem(byte_size(body), size))

    test "a hook that returns the array's key, or drops an object on the way, fails the step" do
      opts =
        init!("function head(b) return obj(\"rows\", 1) end\n" <> @each, %{"records_at" => "rows"})

      assert {:error, :invalid_result, message} = ScriptStep.run(~s({"rows":[]}), opts, @context)
      assert message =~ ~s(must not return "rows")
      assert {:error, :invalid_result, ^message} = stream_run(opts, [~s({"rows":[]})])

      opts = init!("function tail(a) return obj() end\n" <> @each, %{"records_at" => "d.rows"})

      assert {:error, :invalid_result, message} =
               ScriptStep.run(~s({"d":{"rows":[]}}), opts, @context)

      assert message =~ ~s(must keep "d" as one object)
    end

    test "a body without the array goes on whole, though head held what came first" do
      opts = init!(@hooks, %{"records_at" => "rows"})
      body = ~s({"invoice_number":"98","lines":[1]})

      assert {:skip, ^body, :records_not_found} =
               stream_run(opts, [
                 binary_part(body, 0, 9),
                 binary_part(body, 9, byte_size(body) - 9)
               ])

      # A body that ends while before still holds its start.
      cut = ~s({"invoice_number":"98")
      assert {:skip, ^cut, :records_not_found} = stream_run(opts, [cut])
    end

    test "tail(t, stats, h) also gets the keys before the array" do
      source = """
      function each(r) return r end
      function tail(a, stats, b)
        return obj("total", a.total, "invoice_copy", b and b.invoice, "rows_seen", stats.records)
      end
      """

      opts = init!(source, %{"records_at" => "rows"})
      assert opts.keep_head

      body = ~s({"invoice":"98", "rows":[{"i":1}],"total":3})
      expected = ~s({"rows":[{"i":1}],"total":3,"invoice_copy":"98","rows_seen":1})
      assert {:ok, ^expected, _summary} = ScriptStep.run(body, opts, @context)

      # What comes before the array is held until it begins.
      {:ok, _first, state} = ScriptStep.stream_init(opts, @context)
      assert {:ok, out, _state} = CallAdapter.stream_chunk(~s({"invoice":"98", ), state)
      assert IO.iodata_to_binary(out) == ""

      assert {:ok, ^expected, _summary} =
               stream_run(opts, [
                 binary_part(body, 0, 10),
                 binary_part(body, 10, byte_size(body) - 10)
               ])

      # A two-parameter tail keeps nothing.
      refute init!("function each(r) return r end\nfunction tail(a, s) end", %{
               "records_at" => "rows"
             }).keep_head
    end

    test "head and tail need an array inside the body" do
      assert {:error, [message]} = Script.init(settings("function head(b) end\n" <> @each))
      assert message =~ "stream { from"

      # Without each they are the script's own functions.
      assert init!("function tail(x) return x end\nreturn res.body").hooks == []
    end

    test "as renames the array, held and streamed alike" do
      opts = init!(~s(stream { from = "rows", as = "lines" }\n) <> @each)
      assert opts.records_as == "lines"
      body = ~s({ "n" : 1, "rows" : [{"Id":1}], "t" : 2 })
      expected = ~s({"lines":[{"id":1,"tag":"seen"}]})

      assert {:ok, ^expected, _summary} = ScriptStep.run(body, opts, @context)

      for i <- 0..byte_size(body) do
        pieces = [binary_part(body, 0, i), binary_part(body, i, byte_size(body) - i)]
        assert {:ok, ^expected, _summary} = stream_run(opts, pieces), inspect(pieces)
      end

      # The same name as the input's is no rename: the bytes go as they came.
      assert init!(~s(stream { from = "rows", as = "rows" }\n) <> @each).records_as == nil
    end

    test "as = \"$\" sends the array alone; head may only set locals" do
      source = """
      stream { from = "data.rows", as = "$" }
      local n
      function head(b) n = b.data.n end
      function each(r) return obj("id", r.Id, "n", n) end
      """

      opts = init!(source)
      assert opts.records_as == :root
      body = ~s({"x":1,"data":{"n":7,"rows":[{"Id":1},{"Id":2}],"y":2},"t":3})
      expected = ~s([{"id":1,"n":7},{"id":2,"n":7}])

      assert {:ok, ^expected, _summary} = ScriptStep.run(body, opts, @context)

      assert {:ok, ^expected, _summary} =
               stream_run(opts, [
                 binary_part(body, 0, 25),
                 binary_part(body, 25, byte_size(body) - 25)
               ])

      # Without the array, the body goes on whole.
      assert {:skip, ~s({"x":1}), :records_not_found} = stream_run(opts, [~s({"x":1})])

      returning =
        init!(~s|stream { from = "rows", as = "$" }\nfunction head(b) return b end\n| <> @each)

      assert {:error, :invalid_result, message} =
               ScriptStep.run(~s({"rows":[]}), returning, @context)

      assert message =~ "head returns nil"

      assert {:error, [message]} =
               Script.init(
                 settings(~s|stream { from = "rows", as = "$" }\nfunction tail(a) end\n| <> @each)
               )

      assert message =~ "remove tail"
    end

    test "a body whose array begins past the most held before one goes on unchanged" do
      opts = init!(@each, %{"records_at" => "rows"})
      pad = String.duplicate("x", JsonPathSeek.max_head_bytes())
      body = ~s({"pad":") <> pad <> ~s(","rows":[{"Id":1}]})

      pieces = for <<piece::binary-size(1_048_576) <- body>>, do: piece

      rest =
        binary_part(
          body,
          length(pieces) * 1_048_576,
          byte_size(body) - length(pieces) * 1_048_576
        )

      assert {:skip, out, :records_not_found} = stream_run(opts, pieces ++ [rest])
      assert out == body
      assert {:skip, :records_not_found} = ScriptStep.run(body, opts, @context)
    end

    test "a global named head that is not the hook is never called" do
      source = """
      head = "Invoice"
      function each(r) return r end
      function tail(t, stats, h) return obj("label", head, "n", h.n) end
      """

      opts = init!(source, %{"records_at" => "rows"})
      assert opts.hooks == ["tail"]
      body = ~s({"n":1,"rows":[{"i":1}]})
      expected = ~s({"rows":[{"i":1}],"label":"Invoice","n":1})

      assert {:ok, ^expected, _summary} = ScriptStep.run(body, opts, @context)
      assert {:ok, ^expected, _summary} = stream_run(opts, [body])
    end

    test "the stream line's omit settings apply to what each, head and tail return" do
      source = """
      stream { from = "data.rows", omit_nulls = "objects", omit_empty = true }
      function head(h) return obj("x", nil, "data", obj("m", nil)) end
      function each(r) return obj("id", r.id, "note", r.note, "meta", obj("a", nil)) end
      function tail(t) return obj("data", obj("z", nil), "status", "UP", "error", obj("type", nil, "message", nil)) end
      """

      opts = init!(source)
      assert opts.omit == %{nulls: :objects, empty: true}

      body = ~s({"x":1,"data":{"m":2,"rows":[{"id":1},{"note":null}]},"t":3})

      # head and tail keep `data`, which the array is in, though it is left
      # empty; the second element is left empty and dropped as one.
      expected = ~s({"data":{"rows":[{"id":1}]},"status":"UP"})

      assert {:ok, ^expected, %{records: 2, dropped: 1}} = ScriptStep.run(body, opts, @context)

      assert {:ok, ^expected, %{records: 2, dropped: 1}} =
               stream_run(opts, [
                 binary_part(body, 0, 30),
                 binary_part(body, 30, byte_size(body) - 30)
               ])

      assert {:error, [message]} =
               Script.init(
                 settings(
                   ~s|stream { from = "rows", omit_nulls = x }\nfunction each(r) return r end\n|
                 )
               )

      assert message =~ "literal string"

      assert {:error, [message]} =
               Script.init(
                 settings(
                   ~s|stream { from = "rows", omit_empty = "yes" }\nfunction each(r) return r end\n|
                 )
               )

      assert message =~ "true or false"
    end
  end
end
