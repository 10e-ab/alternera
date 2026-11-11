defmodule AlterneraProxy.Editing.CacheDocumentTest do
  @moduledoc """
  The cache container in a shared editing session (spec 062 S2): its steps
  are the list `"<cache id>/steps"`, its own settings change with
  `set_cache`, and a diff between two documents produces those operations.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Editing.Diff
  alias AlterneraProxy.Editing.Document

  defp rewrite(id),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-#{id}" => "1"}}]}
    }

  defp doc do
    Document.from_stored(%{
      name: "Rates",
      host_pattern: "api.example.com",
      priority: 100,
      enabled: true,
      conditions: [],
      before: [
        %{
          "id" => "rates",
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{"key" => "${path}"},
          "steps" => [rewrite("a")]
        }
      ],
      implementation: [%{"id" => "up", "type" => "upstream"}],
      after: [],
      on_error: []
    })
  end

  defp apply!(doc, op) do
    {:ok, doc, applied} = Document.apply(doc, op)
    {doc, applied}
  end

  test "its steps are a list a node goes into and out of" do
    assert "rates/steps" in Document.lists(doc())

    {doc, _} =
      apply!(doc(), %{"type" => "insert_node", "list" => "rates/steps", "node" => rewrite("b")})

    assert ["a", "b"] = doc |> Document.list("rates/steps") |> Enum.map(& &1["id"])

    {doc, _} =
      apply!(doc, %{"type" => "move_node", "id" => "b", "list" => "before", "index" => 0})

    assert ["a"] = doc |> Document.list("rates/steps") |> Enum.map(& &1["id"])
  end

  test "a new cache node gets an id a save would give it" do
    {doc, applied} =
      apply!(doc(), %{
        "type" => "insert_node",
        "list" => "before",
        "node" => %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{},
          "steps" => []
        }
      })

    assert %{"id" => "cache-1"} = applied["node"]
    assert Document.find(doc, "cache-1")
  end

  test "set_cache sets and clears its own fields" do
    {doc, _} =
      apply!(doc(), %{"type" => "set_cache", "id" => "rates", "field" => "ttl", "value" => "60"})

    assert Document.find(doc, "rates")["settings"]["ttl"] == 60

    {doc, _} =
      apply!(doc, %{"type" => "set_cache", "id" => "rates", "field" => "key", "value" => " "})

    refute Map.has_key?(Document.find(doc, "rates")["settings"], "key")

    assert {:error, {:invalid, _}} =
             Document.apply(doc, %{"type" => "set_cache", "id" => "rates", "field" => "color"})

    assert {:error, {:invalid, _}} =
             Document.apply(doc, %{"type" => "set_cache", "id" => "a", "field" => "ttl"})
  end

  test "a diff carries the changed cache fields as set_cache" do
    current = doc()

    wanted =
      Map.update!(current, "before", fn [node] ->
        [update_in(node["settings"], &(&1 |> Map.put("ttl", 30) |> Map.put("store", "rates")))]
      end)

    ops = Diff.diff(current, wanted).ops

    assert %{"type" => "set_cache", "id" => "rates", "field" => "ttl", "value" => 30} in ops

    assert %{"type" => "set_cache", "id" => "rates", "field" => "store", "value" => "rates"} in ops
  end

  test "set_cache sets a response cache's rules whole, and an empty object removes them" do
    response_doc =
      Document.from_stored(%{
        name: "Rates",
        host_pattern: "api.example.com",
        priority: 100,
        enabled: true,
        conditions: [],
        before: [],
        implementation: [
          %{
            "id" => "rc",
            "type" => "around",
            "plugin" => "response_cache",
            "settings" => %{},
            "steps" => [%{"id" => "up", "type" => "upstream"}]
          }
        ],
        after: [],
        on_error: []
      })

    rules = %{"statuses" => [200, 404], "status_header" => true}

    {doc, applied} =
      apply!(response_doc, %{
        "type" => "set_cache",
        "id" => "rc",
        "field" => "response",
        "value" => rules
      })

    assert applied["field"] == "response"
    assert Document.find(doc, "rc")["settings"]["response"] == rules

    {doc, _} =
      apply!(doc, %{"type" => "set_cache", "id" => "rc", "field" => "response", "value" => %{}})

    refute Map.has_key?(Document.find(doc, "rc")["settings"], "response")

    {doc, _} =
      apply!(doc, %{"type" => "set_cache", "id" => "rc", "field" => "response", "value" => rules})

    {doc, _} =
      apply!(doc, %{"type" => "set_cache", "id" => "rc", "field" => "response", "value" => nil})

    refute Map.has_key?(Document.find(doc, "rc")["settings"], "response")

    # A diff carries a changed `response` as one set_cache.
    wanted =
      Map.update!(response_doc, "implementation", fn [node] ->
        [put_in(node, ["settings", "response"], rules)]
      end)

    assert %{"type" => "set_cache", "id" => "rc", "field" => "response", "value" => rules} in Diff.diff(
             response_doc,
             wanted
           ).ops
  end

  test "round-trips to the stored shape" do
    stored = Document.to_stored(doc())

    assert [
             %{
               "type" => "around",
               "plugin" => "response_cache",
               "id" => "rates",
               "settings" => %{"key" => "${path}"}
             }
           ] =
             stored[:before] || stored["before"]
  end
end
