defmodule AlterneraProxy.Editing.TestDiffTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AlterneraProxy.Editing.TestDiff
  alias AlterneraProxy.Editing.TestDocument
  alias AlterneraProxy.Editing.TestDraftDiff

  defp doc do
    TestDocument.from_stored(%{
      name: "Orders mock",
      type: :mock,
      status_code: 200,
      conditions: [%{"type" => "method", "value" => "POST"}],
      response_headers: %{"a" => "1", "b" => "2"},
      request_headers: %{"Authorization" => "Bearer x"},
      query_params: %{"page" => "1"},
      labels: %{"team" => "core"}
    })
  end

  defp apply_all(doc, ops) do
    Enum.reduce(ops, doc, fn op, doc ->
      {:ok, doc, _op} = TestDocument.apply(doc, op)
      doc
    end)
  end

  test "nothing changed, nothing sent" do
    assert TestDiff.diff(doc(), doc()) == []
  end

  test "a header inserted above another is one add_header, not a shift of every row" do
    current = doc()
    [a, b] = current["response_headers"]
    new = %{"id" => "rh-new", "name" => "x", "value" => "", "enabled" => true}
    wanted = Map.put(current, "response_headers", [new, a, b])

    assert [%{"type" => "add_header", "index" => 0, "row" => ^new}] =
             TestDiff.diff(current, wanted)
  end

  test "a changed row field is one set_header; a removed row one remove_header" do
    current = doc()
    [a, b] = current["response_headers"]
    wanted = Map.put(current, "response_headers", [Map.put(a, "value", "9")])

    assert TestDiff.diff(current, wanted) == [
             %{"type" => "remove_header", "id" => b["id"]},
             %{"type" => "set_header", "id" => a["id"], "field" => "value", "value" => "9"}
           ]
  end

  test "a condition changes field by field; one that loses a field is replaced" do
    current = doc()
    [c] = current["conditions"]
    wanted = Map.put(current, "conditions", [Map.put(c, "value", "GET")])

    assert TestDiff.diff(current, wanted) == [
             %{"type" => "set_condition", "id" => c["_eid"], "field" => "value", "value" => "GET"}
           ]

    smaller = Map.delete(c, "value")

    assert TestDiff.diff(current, Map.put(current, "conditions", [smaller])) == [
             %{"type" => "replace_condition", "id" => c["_eid"], "condition" => smaller}
           ]
  end

  test "a renamed entry is a rename_entry, with its new value after it" do
    current = doc()
    wanted = Map.put(current, "request_headers", %{"X-Auth" => "Bearer y"})

    assert TestDiff.diff(current, wanted) == [
             %{
               "type" => "rename_entry",
               "list" => "request_headers",
               "from" => "Authorization",
               "to" => "X-Auth"
             },
             %{
               "type" => "set_entry",
               "list" => "request_headers",
               "name" => "X-Auth",
               "value" => "Bearer y"
             }
           ]
  end

  test "a field the viewer did not change is never sent" do
    current = Map.put(doc(), "response_text_body", "secret")
    wanted = Map.put(current, "name", "Renamed")
    assert [%{"type" => "set_field", "field" => "name"}] = TestDiff.diff(current, wanted)
  end

  property "the operations reach the wanted document" do
    check all(
            name <- string(:alphanumeric),
            status <- integer(100..599),
            header_values <- list_of(string(:alphanumeric), max_length: 4),
            drop_first? <- boolean(),
            params <-
              map_of(string(:alphanumeric, min_length: 1), string(:alphanumeric), max_length: 3),
            labels <-
              map_of(string(:alphanumeric, min_length: 1), string(:alphanumeric), max_length: 3)
          ) do
      current = doc()

      rows =
        header_values
        |> Enum.with_index()
        |> Enum.map(fn {value, i} ->
          %{"id" => "rh-n#{i}", "name" => "h#{i}", "value" => value, "enabled" => true}
        end)

      kept =
        if drop_first?, do: tl(current["response_headers"]), else: current["response_headers"]

      wanted =
        current
        |> Map.put("name", name)
        |> Map.put("status_code", status)
        |> Map.put("response_headers", rows ++ kept)
        |> Map.put("query_params", params)
        |> Map.put("labels", labels)

      reached = apply_all(current, TestDiff.diff(current, wanted))
      assert Map.delete(reached, "_seq") == Map.delete(wanted, "_seq")
    end
  end

  describe "TestDraftDiff.diff/3" do
    test "names each change with who made it" do
      base = doc()
      [a, _b] = base["response_headers"]

      draft =
        apply_all(base, [
          %{"type" => "set_field", "field" => "status_code", "value" => 404},
          %{"type" => "set_header", "id" => a["id"], "field" => "value", "value" => "9"},
          %{"type" => "set_entry", "list" => "query_params", "name" => "q", "value" => "x"}
        ])

      log = [
        %{"type" => "set_field", "field" => "status_code", "by" => "Ada", "at" => "t1"},
        %{
          "type" => "set_header",
          "target" => a["id"],
          "field" => "value",
          "by" => "Bob",
          "at" => "t2"
        },
        %{
          "type" => "set_entry",
          "target" => "query_params",
          "name" => "q",
          "by" => "Ada",
          "at" => "t3"
        }
      ]

      items = TestDraftDiff.diff(base, draft, log)

      assert %{from: 200, to: 404, by: ["Ada"]} =
               Enum.find(items, &(&1.node == "meta" and &1.field == "status_code"))

      assert %{kind: :changed, field: "a", by: ["Bob"]} =
               Enum.find(items, &(&1.node == "response_headers"))

      assert %{to: "x", by: ["Ada"]} = Enum.find(items, &(&1.node == "query_params"))
    end
  end
end
