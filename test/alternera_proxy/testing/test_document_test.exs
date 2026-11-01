defmodule AlterneraProxy.Testing.TestDocumentTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AlterneraProxy.Testing.TestDocument

  defp stored do
    %{
      name: "Orders mock",
      description: nil,
      type: :mock,
      enabled: true,
      priority: 100,
      host_pattern: "api.example.com",
      status_code: 201,
      response_text_body: ~s({"ok":true}),
      response_binary_body: <<0, 1, 2, 255>>,
      response_storage_type: :inline_text,
      source_exchange_snapshot_at: ~U[2026-10-17 10:00:00.000000Z],
      conditions: [
        %{"type" => "method", "value" => "POST"},
        %{"type" => "path", "pattern" => "/orders", "operator" => "equals"}
      ],
      assertions: %{"combinator" => "and", "assertions" => [%{"id" => "a1", "type" => "status"}]},
      response_headers: %{
        "content-type" => "application/json",
        "x-trace" => "abc",
        "content-length" => "11"
      },
      request_headers: %{"Authorization" => "Bearer x"},
      query_params: %{"page" => "1"},
      labels: %{"team" => "core"},
      last_executed_at: ~U[2026-10-17 11:00:00.000000Z],
      update_available: true
    }
  end

  defp apply!(doc, op) do
    {:ok, doc, _op} = TestDocument.apply(doc, op)
    doc
  end

  describe "from_stored/1 and to_stored/1" do
    test "a stored test round-trips, binary bodies as base64 in the document" do
      doc = TestDocument.from_stored(stored())

      assert doc["type"] == "mock"
      assert doc["response_binary_body"] == Base.encode64(<<0, 1, 2, 255>>)
      assert doc["source_exchange_snapshot_at"] == "2026-10-17T10:00:00.000000Z"
      assert Enum.map(doc["conditions"], & &1["_eid"]) == ["cond-1", "cond-2"]

      back = TestDocument.to_stored(doc)
      assert back.response_binary_body == <<0, 1, 2, 255>>

      assert back.conditions == %{
               "item_0" => %{"type" => "method", "value" => "POST"},
               "item_1" => %{"type" => "path", "pattern" => "/orders", "operator" => "equals"}
             }

      # A stored map keeps its keys; a condition added after it takes the
      # first free item_<n>.
      keyed =
        stored()
        |> Map.put(:conditions, %{"0" => %{"type" => "method"}, "7" => %{"type" => "port"}})
        |> TestDocument.from_stored()
        |> apply!(%{"type" => "add_condition", "condition" => %{"type" => "path"}})

      assert keyed
             |> TestDocument.to_stored()
             |> Map.fetch!(:conditions)
             |> Map.keys()
             |> Enum.sort() ==
               ["0", "7", "item_2"]

      assert back.request_headers == %{"Authorization" => "Bearer x"}
      assert back.labels == %{"team" => "core"}
    end

    test "fields the system maintains are not in the document" do
      doc = TestDocument.from_stored(stored())
      refute Map.has_key?(doc, "last_executed_at")
      refute Map.has_key?(doc, "update_available")
      refute Map.has_key?(TestDocument.to_stored(doc), :last_executed_at)
    end

    test "response headers are rows with ids; a mock's reserved ones are dropped" do
      doc = TestDocument.from_stored(stored())

      assert [
               %{"id" => "rh-3", "name" => "content-type", "enabled" => true},
               %{"id" => "rh-4", "name" => "x-trace", "value" => "abc"}
             ] = doc["response_headers"]

      assert TestDocument.to_stored(doc).response_headers == %{
               "content-type" => "application/json",
               "x-trace" => "abc"
             }
    end

    test "a spy keeps reserved headers; disabled and nameless rows are not stored" do
      doc =
        stored()
        |> Map.put(:type, :spy)
        |> TestDocument.from_stored()
        |> apply!(%{"type" => "add_header", "row" => %{"name" => "", "value" => "x"}})

      assert Enum.any?(doc["response_headers"], &(&1["name"] == "content-length"))
      [first | _] = doc["response_headers"]

      doc =
        apply!(doc, %{
          "type" => "set_header",
          "id" => first["id"],
          "field" => "enabled",
          "value" => false
        })

      stored_headers = TestDocument.to_stored(doc).response_headers
      refute Map.has_key?(stored_headers, first["name"])
      refute Map.has_key?(stored_headers, "")
    end

    test "the editor's structured header map is read in key order" do
      doc =
        TestDocument.from_stored(%{
          type: :mock,
          response_headers: %{
            "1" => %{"name" => "b", "value" => "2", "enabled" => false},
            "0" => %{"name" => "a", "value" => "1", "enabled" => true}
          }
        })

      assert Enum.map(doc["response_headers"], &{&1["name"], &1["enabled"]}) ==
               [{"a", true}, {"b", false}]
    end

    test "changed_fields/2 names only what the draft changed" do
      base = TestDocument.from_stored(stored())
      doc = apply!(base, %{"type" => "set_field", "field" => "status_code", "value" => 404})
      assert TestDocument.changed_fields(doc, base) == %{status_code: 404}
    end
  end

  describe "apply/2" do
    setup do
      {:ok, doc: TestDocument.from_stored(stored())}
    end

    test "set_field sets a field and refuses another", %{doc: doc} do
      assert {:ok, doc, _} =
               TestDocument.apply(doc, %{"type" => "set_field", "field" => "name", "value" => "N"})

      assert doc["name"] == "N"

      assert {:error, {:invalid, _}} =
               TestDocument.apply(doc, %{
                 "type" => "set_field",
                 "field" => "update_available",
                 "value" => true
               })

      assert {:error, {:invalid, _}} =
               TestDocument.apply(doc, %{
                 "type" => "set_field",
                 "field" => "response_binary_body",
                 "value" => "not base64!"
               })
    end

    test "conditions: add mints an id, set and replace keep it, remove", %{doc: doc} do
      {:ok, doc, op} =
        TestDocument.apply(doc, %{"type" => "add_condition", "condition" => %{"type" => "port"}})

      eid = op["condition"]["_eid"]
      assert eid == "cond-5"

      doc =
        apply!(doc, %{"type" => "set_condition", "id" => eid, "field" => "value", "value" => 443})

      assert List.last(doc["conditions"])["value"] == 443

      doc =
        apply!(doc, %{
          "type" => "replace_condition",
          "id" => eid,
          "condition" => %{"type" => "method"}
        })

      assert List.last(doc["conditions"]) == %{"type" => "method", "_eid" => eid}
      doc = apply!(doc, %{"type" => "remove_condition", "id" => eid})
      assert length(doc["conditions"]) == 2

      assert {:error, :gone} =
               TestDocument.apply(doc, %{"type" => "remove_condition", "id" => eid})
    end

    test "headers: add at an index, set a field, refuse a bad field or value", %{doc: doc} do
      {:ok, doc, op} =
        TestDocument.apply(doc, %{
          "type" => "add_header",
          "row" => %{"name" => "x-new"},
          "index" => 0
        })

      id = op["row"]["id"]
      assert [%{"id" => ^id, "value" => "", "enabled" => true} | _] = doc["response_headers"]
      doc = apply!(doc, %{"type" => "set_header", "id" => id, "field" => "value", "value" => "v"})
      assert hd(doc["response_headers"])["value"] == "v"

      assert {:error, {:invalid, _}} =
               TestDocument.apply(doc, %{
                 "type" => "set_header",
                 "id" => id,
                 "field" => "id",
                 "value" => "x"
               })

      assert {:error, {:invalid, _}} =
               TestDocument.apply(doc, %{
                 "type" => "set_header",
                 "id" => id,
                 "field" => "enabled",
                 "value" => "yes"
               })

      assert {:error, :gone} =
               TestDocument.apply(doc, %{
                 "type" => "set_header",
                 "id" => "rh-99",
                 "field" => "value",
                 "value" => "v"
               })
    end

    test "entries: set, rename (refused onto a taken name), remove", %{doc: doc} do
      doc =
        apply!(doc, %{
          "type" => "set_entry",
          "list" => "query_params",
          "name" => "q",
          "value" => "x"
        })

      assert {:error, {:invalid, _}} =
               TestDocument.apply(doc, %{
                 "type" => "rename_entry",
                 "list" => "query_params",
                 "from" => "q",
                 "to" => "page"
               })

      doc =
        apply!(doc, %{
          "type" => "rename_entry",
          "list" => "query_params",
          "from" => "q",
          "to" => "search"
        })

      assert doc["query_params"] == %{"page" => "1", "search" => "x"}
      doc = apply!(doc, %{"type" => "remove_entry", "list" => "query_params", "name" => "search"})
      assert doc["query_params"] == %{"page" => "1"}

      assert {:error, :gone} =
               TestDocument.apply(doc, %{
                 "type" => "remove_entry",
                 "list" => "query_params",
                 "name" => "nope"
               })
    end

    test "labels, and a malformed or unknown operation", %{doc: doc} do
      doc = apply!(doc, %{"type" => "set_label", "key" => "env", "value" => "prod"})
      doc = apply!(doc, %{"type" => "remove_label", "key" => "team"})
      assert doc["labels"] == %{"env" => "prod"}
      assert {:error, {:invalid, _}} = TestDocument.apply(doc, %{"type" => "insert_node"})
      assert {:error, {:invalid, _}} = TestDocument.apply(doc, "nope")
    end
  end

  property "any sequence of row additions keeps every id unique" do
    check all(
            ops <-
              list_of(
                one_of([
                  constant(%{"type" => "add_condition", "condition" => %{"type" => "method"}}),
                  constant(%{"type" => "add_header", "row" => %{"name" => "x"}}),
                  map(string(:alphanumeric, min_length: 1), fn id ->
                    %{"type" => "add_header", "row" => %{"name" => "y", "id" => "rh-" <> id}}
                  end),
                  constant(%{"type" => "add_condition", "condition" => %{"_eid" => "cond-1"}})
                ]),
                max_length: 30
              )
          ) do
      doc =
        Enum.reduce(ops, TestDocument.from_stored(stored()), fn op, doc ->
          {:ok, doc, _} = TestDocument.apply(doc, op)
          doc
        end)

      conditions = Enum.map(doc["conditions"], & &1["_eid"])
      headers = Enum.map(doc["response_headers"], & &1["id"])
      assert conditions == Enum.uniq(conditions)
      assert headers == Enum.uniq(headers)
    end
  end
end
