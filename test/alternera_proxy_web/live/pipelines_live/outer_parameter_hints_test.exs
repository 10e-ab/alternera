defmodule AlterneraProxyWeb.PipelinesLive.OuterParameterHintsTest do
  @moduledoc """
  The names an Outer pipeline parameter target suggests: the inner
  parameters the wrappers around the pipeline declare
  (`PipelinesLive.Editor.with_path_hints/3`, `:outer`), handed to the To
  pickers as the `"outer"` suggestions (`LocationPicker.hints/2`).
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Plugin.Editor.LocationPicker
  alias AlterneraProxyWeb.PipelinesLive.Editor

  @host "outer-hints.example.com"
  @continue %{"id" => "next", "plugin" => "continue"}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    wrapper =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "platform · health",
        host_pattern: @host,
        priority: 50,
        parameters: [
          %{"name" => "health", "kind" => "inner", "type" => "json"},
          %{"name" => "api_name", "kind" => "inner"},
          %{"name" => "lang", "kind" => "input"}
        ],
        before: [],
        implementation: [@continue],
        after: []
      })

    endpoint =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "api · health",
        host_pattern: @host,
        priority: 100,
        before: [],
        implementation: [
          %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
        ],
        after: []
      })

    {:ok, wrapper: wrapper, endpoint: endpoint}
  end

  test "suggests the inner parameters of the wrappers around the pipeline, not their inputs",
       %{wrapper: wrapper, endpoint: endpoint} do
    hints =
      Editor.with_path_hints(%{}, endpoint, Editor.outer_names(endpoint, [wrapper, endpoint]))

    assert Enum.map(hints.outer, &elem(&1, 0)) == ["health", "api_name"]
    assert LocationPicker.hints(hints, %{})["outer"] == ~s(["health","api_name"])
  end

  test "suggests none without a wrapper around it", %{endpoint: endpoint, wrapper: wrapper} do
    assert Editor.outer_names(wrapper, [wrapper, endpoint]) == []
    assert Editor.with_path_hints(%{}, endpoint).outer == []
    assert LocationPicker.hints(Editor.with_path_hints(%{}, endpoint), %{})["outer"] == nil
  end
end
