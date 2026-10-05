defmodule ReactiveProxy.PluginContractTest do
  @moduledoc """
  Every installed plugin keeps the `ReactiveProxy.Plugin` contract: metadata
  the registry and the picker read, settings that prepare once into plain
  data the compiler can embed, and phases that return the declared shapes.
  A new plugin is checked by being registered; nothing here names one.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Plugins

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "contract",
    step: 0,
    phase: :request
  }

  # Calls go through apply/3: the type checker would otherwise flag calls to
  # optional phases a plugin does not export, which function_exported?/3
  # already guards.
  defp call(plugin, fun, args), do: apply(plugin, fun, args)

  defp cont?({:cont, %{}}), do: true
  defp cont?({:cont, %{}, %{} = extras}), do: Map.keys(extras) -- [:directives, :summary] == []
  defp cont?(_other), do: false

  test "the registry lists the built-in plugins" do
    ids = Enum.map(Plugins.all(), & &1.__plugin__().id)
    assert "request_transform" in ids
    assert "response_transform" in ids
    assert "configuration" in ids
    refute "transform" in ids
  end

  test "plugin ids are unique" do
    ids = Enum.map(Plugins.all(), & &1.__plugin__().id)
    assert ids == Enum.uniq(ids)
  end

  test "fetch/1 finds each plugin by id and refuses an unknown one" do
    for plugin <- Plugins.all() do
      assert {:ok, ^plugin} = Plugins.fetch(plugin.__plugin__().id)
    end

    assert :error = Plugins.fetch("no-such-plugin")
  end

  for plugin <- ReactiveProxy.Plugins.all() do
    @plugin plugin
    describe inspect(plugin) do
      test "declares an id, a name and a description" do
        meta = call(@plugin, :__plugin__, [])
        assert is_binary(meta.id) and meta.id != ""
        assert is_binary(meta.name) and meta.name != ""
        assert is_binary(meta.description) and meta.description != ""
        assert is_nil(meta.feature) or is_atom(meta.feature)
      end

      test "empty settings prepare into plain data that survives a round trip through source" do
        assert {:ok, opts} = call(@plugin, :init, [%{}])
        source = inspect(opts, limit: :infinity, printable_limit: :infinity)
        assert {^opts, _binding} = Code.eval_string(source)
      end

      test "garbage settings are refused with messages, never a raise" do
        for garbage <- [%{"no-such-setting" => 1}, %{"request" => "x", "timeout_ms" => "x"}] do
          assert {:error, [message | _]} = call(@plugin, :init, [garbage])
          assert is_binary(message)
        end
      end

      test "requirements name only the optional phases" do
        {:ok, opts} = call(@plugin, :init, [%{}])

        assert call(@plugin, :requirements, [opts]) -- [:response, :request_body, :response_body] ==
                 []
      end

      test "each exported phase returns the declared shape" do
        {:ok, opts} = call(@plugin, :init, [%{}])
        request = %{method: "GET", host: "example.com", url: "http://example.com/", headers: %{}}

        if function_exported?(@plugin, :request, 3) do
          assert cont?(call(@plugin, :request, [request, opts, @context]))
        end

        if function_exported?(@plugin, :response, 3) do
          response = %{status: 200, headers: %{}, body: ""}
          assert cont?(call(@plugin, :response, [response, opts, %{@context | phase: :response}]))
        end

        for {phase, fun} <- [request_body: :request_body, response_body: :response_body],
            function_exported?(@plugin, fun, 3) do
          result = apply(@plugin, fun, ["body", opts, %{@context | phase: phase}])
          assert match?({:ok, b, %{}} when is_binary(b), result) or match?({:skip, _}, result)
        end
      end

      test "names an editor module and describes a step" do
        assert is_atom(call(@plugin, :editor, []))
        assert is_binary(call(@plugin, :describe, [%{}]))
      end
    end
  end
end
