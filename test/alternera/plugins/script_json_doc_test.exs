defmodule Alternera.Plugins.ScriptJsonDocTest do
  @moduledoc """
  `req.json` / `res.json`: the body read through its JSON document as a
  lazy table, and a returned `json` written back as edits of the document
  (`Script.JsonEdits`), the untouched bytes as they came; over a body in
  memory and one held in a file, which is never read whole for it.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.JsonDoc
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Provisional.HeapPeak
  alias Alternera.Plugins.Script
  alias Alternera.Plugins.Script.Reads
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "script",
    step: 2,
    phase: :response_body,
    content_type: "application/json"
  }

  setup do
    dir = Path.join(System.tmp_dir!(), "script_json_doc_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp init!(source),
    do: ScriptStep.init!(%{"direction" => "response", "language" => "lua", "source" => source})

  defp run(source, body), do: ScriptStep.run(body, init!(source), @context)

  # The body the step leaves, as text.
  defp body_after(source, body) do
    case run(source, body) do
      {:ok, out, _summary} -> text(out)
      {:ok, out, _summary, _extras} -> text(out)
    end
  end

  defp text(%JsonDoc{} = doc), do: JsonDoc.to_binary(doc)
  defp text({:file, path, _size}), do: File.read!(path)
  defp text({:inline, text}), do: text
  defp text(binary) when is_binary(binary), do: binary

  defp file(dir, bytes) do
    path = Path.join(dir, "body-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  # A body of some 100 KB: 2,000 records, so an array write-back can go
  # past the edit limits and a file body is worth not reading whole.
  defp large(extra \\ "") do
    items = Enum.map_join(1..2_000, ", ", &~s({"id": #{&1}, "price": 1.50, "sku": "s-#{&1}"}))
    ~s({"order": {"id": 7, "note": "kept as is"},\n  "items": [#{items}]#{extra}})
  end

  describe "reading" do
    test "res.json reads a field of a small body" do
      assert body_after(~S|return tostring(res.json.order.id)|, ~s({"order": {"id": 7}})) == "7"
    end

    test "res.json reads a field of a large body and of one held in a file", %{dir: dir} do
      source = ~S|return res.json.items[1500].sku .. "/" .. res.json.order.note|
      assert body_after(source, large()) == "s-1500/kept as is"
      assert body_after(source, file(dir, large())) == "s-1500/kept as is"
    end

    test "res.json is nil for a body that is not JSON and for a scalar body is the value" do
      assert body_after(~S|return tostring(res.json)|, "not json") == "nil"
      assert body_after(~S|return tostring(res.json + 1)|, "41") == "42"
    end

    test "json.decode(res.body) still reads the body as before" do
      source = ~S|return tostring(json.decode(res.body).order.id + #res.json.items)|
      assert body_after(source, large()) == "2007"
    end
  end

  describe "writing back" do
    test "a json returned untouched leaves the body as it came", %{dir: dir} do
      body = ~s({ "a" : 1.50 ,  "b": [ 1 , 2 ] })
      assert {:ok, ^body, _summary} = run("return res.json", body)

      held = file(dir, large())
      assert {:ok, ^held, _summary} = run("local _ = res.json.items[3].id\nreturn res.json", held)
    end

    test "a changed value is the only change: whitespace and spellings stay" do
      body = ~s({ "order" : { "id" : 7, "price" : 1.50 },  "tags": [ "a" , "b" ] })

      assert body_after("res.json.order.id = 9\nreturn res.json", body) ==
               ~s({ "order" : { "id" : 9, "price" : 1.50 },  "tags": [ "a" , "b" ] })

      # Written back as it was read: no change.
      assert body_after("res.json.order.price = res.json.order.price\nreturn res.json", body) ==
               body
    end

    test "keys added and removed, elements dropped from the end, on a large body", %{dir: dir} do
      source = """
      res.json.order.note = nil
      res.json.order.state = "paid"
      res.json.items[2].price = 3
      table.remove(res.json.items)
      return res.json
      """

      for body <- [large(), file(dir, large())] do
        out = Jason.decode!(body_after(source, body))
        assert out["order"] == %{"id" => 7, "state" => "paid"}
        assert length(out["items"]) == 1_999
        assert Enum.at(out["items"], 1)["price"] == 3
        assert Enum.at(out["items"], 0)["price"] == 1.5
      end

      # Untouched records keep their bytes.
      assert body_after(source, large()) =~ ~s({"id": 1, "price": 1.50, "sku": "s-1"})
    end

    test "a body held in a file is edited over it, not read whole", %{dir: dir} do
      held = file(dir, large())

      assert {:ok, %JsonDoc{} = doc, _summary} =
               run("res.json.order.id = 8\nreturn res.json", held)

      assert JsonDoc.pieces?(doc)
      assert Jason.decode!(text(doc))["order"]["id"] == 8
    end

    test "an array that grew is written whole, its untouched records as they were", %{dir: dir} do
      source = "table.insert(res.json.items, {id = 0})\nreturn res.json"

      for body <- [large(), file(dir, large())] do
        out = body_after(source, body)
        assert out =~ ~s({"id": 2000, "price": 1.50, "sku": "s-2000"},{"id":0}])
        assert length(Jason.decode!(out)["items"]) == 2_001
      end
    end

    test "an alias is written at its new place, never taken as untouched" do
      source = "res.json.items[2] = res.json.items[1]\nreturn res.json"

      for body <- [large(), ~s({"items": [{"id": 1}, {"id": 2}]})] do
        items = Jason.decode!(body_after(source, body))["items"]
        assert Enum.at(items, 1) == Enum.at(items, 0)
        assert Enum.at(items, 1)["id"] == 1
      end
    end

    test "a body that is one JSON value comes back as it was, quotes included" do
      for body <- [~s("hello"), " 41 ", "true", "null", ~s("a \\"b\\"")] do
        assert {:ok, ^body, _summary} = run("return res.json", body)
      end

      # A changed value is a value like any other: a string written as it is.
      assert body_after(~S|return res.json .. "!"|, ~s("hello")) == "hello!"
    end

    test "an edit over a file is written when the settings name the body as the target",
         %{dir: dir} do
      step = %{
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "res.json.order.id = 8\nreturn res.json",
          "target" => %{"in" => "response_body"}
        }
      }

      pipeline =
        Runner.prepare_pipeline(
          %{id: "p", name: "Json", on_receive: [], on_send: [step], on_error: []},
          %{tenant_id: @context.tenant_id, pipeline_id: "p", pipeline_name: "Json"}
        )

      held = file(dir, large())

      result =
        Runner.run_body(
          [pipeline],
          :response_body,
          held,
          "application/json",
          Runner.exchange(nil)
        )

      assert result.error == nil
      assert Jason.decode!(text(result.body))["order"]["id"] == 8
    end

    test "many edits are written within the step's time, in the script's process" do
      body = "{" <> Enum.map_join(1..4_000, ",", &~s("k#{&1}":1)) <> "}"

      source =
        "local v = string.rep('x', 2000) " <>
          "for i = 1, 4000 do res.json['k' .. i] = v end return res.json"

      started = System.monotonic_time(:millisecond)
      result = ScriptStep.run(body, init!(source), Map.put(@context, :time_left_ms, 300))
      took = System.monotonic_time(:millisecond) - started

      assert {:error, :timeout, _message} = result
      assert took < 3_000
    end

    test "a pipeline is not reached by a name the source computes" do
      source = "return _G['pipe' .. 'line'].call('other')"
      assert Script.inline?(init!(source))

      context =
        Map.put(@context, :call_pipeline, %{state: nil, run: fn _, _, _ -> flunk("ran") end})

      assert {:error, _type, message} = ScriptStep.run("{}", init!(source), context)
      assert message =~ "not available" or message =~ "nil"
    end

    test "a changed root kind or a returned json of another table is handled" do
      assert body_after("res.json[1] = 5\nreturn res.json", ~s({"a": 1})) =~ "5"

      assert {:error, :invalid_result, message} = run("return {a = 1}", ~s({"a": 1}))
      assert message =~ "must return a string"
    end
  end

  describe "a large array" do
    # 5,000 records: past the 4,096 elements from which an array of the
    # document is built an element at a time.
    defp records(n \\ 5_000) do
      items = Enum.map_join(1..n, ", ", &~s({"id": #{&1}, "price": 1.50}))
      "[#{items}]"
    end

    test "reads an element, its length and nothing else", %{dir: dir} do
      source = ~S"""
      return tostring(res.json[2].id) .. "/" .. #res.json .. "/" ..
        tostring(res.json[#res.json].id) .. "/" .. tostring(res.json[0]) .. "/" ..
        tostring(res.json[5001]) .. "/" .. tostring(res.json.id)
      """

      for body <- [records(), file(dir, records())] do
        assert body_after(source, body) == "2/5000/5000/nil/nil/nil"
      end
    end

    test "returned untouched or after reads leaves the body as it came", %{dir: dir} do
      held = file(dir, records())
      assert {:ok, ^held, _summary} = run("local _ = res.json[3].id\nreturn res.json", held)

      body = records()
      assert {:ok, ^body, _summary} = run("local _ = res.json[9].price\nreturn res.json", body)
    end

    test "an element changed is the only change", %{dir: dir} do
      source = "res.json[3].price = 9\nres.json[4000].note = \"x\"\nreturn res.json"

      for body <- [records(), file(dir, records())] do
        out = body_after(source, body)
        assert out =~ ~s({"id": 3, "price": 9}, {"id": 4, "price": 1.50})
        assert out =~ ~s({"id": 4000, "price": 1.50,"note":"x"})
        assert byte_size(out) == byte_size(records()) + byte_size(~s(9,"note":"x")) - 4
      end
    end

    test "built whole by a write, keeping the elements a script holds", %{dir: dir} do
      source = """
      local second = res.json[2]
      table.remove(res.json)
      second.price = 7
      local n = 0
      for _ in ipairs(res.json) do n = n + 1 end
      res.json[1] = {id = n}
      return res.json
      """

      for body <- [records(), file(dir, records())] do
        items = Jason.decode!(body_after(source, body))
        assert length(items) == 4_999
        assert Enum.at(items, 0) == %{"id" => 4_999}
        assert Enum.at(items, 1) == %{"id" => 2, "price" => 7}
        assert Enum.at(items, 2) == %{"id" => 3, "price" => 1.5}
      end
    end

    test "an element read and then assigned is a change like any other", %{dir: dir} do
      source = """
      local last = res.json[#res.json]
      res.json[#res.json] = nil
      res.json[2] = res.json[1]
      return tostring(last.id) .. "/" .. #res.json .. "/" .. json.encode(res.json[2])
      """

      for body <- [records(), file(dir, records())] do
        assert body_after(source, body) == ~s(5000/4999/{"id":1,"price":1.5})
      end

      dropped = "local _ = res.json[5000].id\nres.json[5000] = nil\nreturn res.json"
      items = Jason.decode!(body_after(dropped, records()))
      assert length(items) == 4_999
    end

    test "encoded or read whole as it now is, read elements and the rest" do
      source = """
      res.json[1].price = 2
      local text = json.encode(res.json)
      return json.encode(merge({}, {first = res.json[1], again = json.decode(text)[1]}))
      """

      assert Jason.decode!(body_after(source, records())) == %{
               "first" => %{"id" => 1, "price" => 2},
               "again" => %{"id" => 1, "price" => 2}
             }

      encoded = body_after("res.json[1].price = 2\nreturn json.encode(res.json)", records())
      assert [%{"price" => 2} | rest] = Jason.decode!(encoded)
      assert length(rest) == 4_999
    end

    # Before, the first touch built a lazy table for every record: some
    # 40 MB of heap for 100,000 records, past a limit sized from the
    # file's index.
    test "of a body in a file costs the records read, not its length", %{dir: dir} do
      held = file(dir, records(100_000))
      HeapPeak.take()
      assert body_after(~S|return tostring(res.json[50000].id)|, held) == "50000"
      assert %{peak_bytes: peak} = HeapPeak.take()
      assert peak < 16_000_000, "peak #{peak}"
    end
  end

  describe "the request in a response step" do
    test "req.json reads the request body; res.json is still the response" do
      view = %{
        Location.empty_view()
        | request_body: ~s({"customer": {"id": "c-1"}})
      }

      context = Map.put(@context, :view, view)
      source = ~S|res.json.customer = req.json.customer.id
return res.json|

      assert {:ok, out, _summary} =
               ScriptStep.run(~s({"total": 3}), init!(source), context)
               |> then(fn
                 {:ok, out, summary, _extras} -> {:ok, out, summary}
                 other -> other
               end)

      assert text(out) == ~s({"total": 3,"customer":"c-1"})
    end
  end

  describe "the claim" do
    test "a document over a file counts its index and a working set, not the file", %{dir: dir} do
      held = file(dir, large())
      {:ok, doc} = JsonDoc.open(held)
      {:file, _path, size} = held

      bytes = Sandbox.input_bytes(%{req: %{}, res: %{body: nil, json: doc}})
      assert bytes == JsonDoc.index_bytes(doc) + min(size, 1_048_576)

      # A body in memory counts once, its document beside it nothing more.
      {:ok, inline} = JsonDoc.open(large())

      assert Sandbox.input_bytes(%{req: %{}, res: %{body: large(), json: inline}}) ==
               byte_size(large())
    end
  end

  describe "the analysis" do
    test "res.json reads the body as res.body does" do
      analysis = Reads.analyse("return res.json.a")
      assert Reads.reads_body?(analysis, "res")
      assert Reads.reads_json?(analysis, "res")
      refute Reads.reads_body_text?(analysis, "res")
    end
  end
end
