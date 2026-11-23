defmodule AlterneraProxy.Plugins.ScriptJsonDocTest do
  @moduledoc """
  `req.json` / `res.json`: the body read through its JSON document as a
  lazy table, and a returned `json` written back as edits of the document
  (`Script.JsonEdits`), the untouched bytes as they came; over a body in
  memory and one held in a file, which is never read whole for it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugins.Script.Reads
  alias AlterneraProxy.Plugins.Script.Sandbox
  alias AlterneraProxy.ScriptStep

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

    test "a changed root kind or a returned json of another table is handled" do
      assert body_after("res.json[1] = 5\nreturn res.json", ~s({"a": 1})) =~ "5"

      assert {:error, :invalid_result, message} = run("return {a = 1}", ~s({"a": 1}))
      assert message =~ "must return a string"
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
