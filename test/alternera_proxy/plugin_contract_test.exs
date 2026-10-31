defmodule AlterneraProxy.PluginContractTest do
  @moduledoc """
  Every installed plugin keeps the `AlterneraProxy.Plugin` contract: metadata
  the registry and the picker read, settings that prepare once into plain
  data the compiler can embed, and phases that return the declared shapes.
  A new plugin is checked by being registered; nothing here names one.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins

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

  # `values` are the step's outputs (`AlterneraProxy.Plugin`, "The exchange").
  defp cont?({:cont, %{}, %{} = extras}),
    do: Map.keys(extras) -- [:directives, :summary, :writes, :values] == []

  defp cont?({:skip, reason}) when is_binary(reason) or is_atom(reason), do: true
  defp cont?(other), do: stops?(other)

  # A step may also answer (Respond) or fail (Fail, and any plugin that
  # reports an error): `{:respond, answer, extras}`, `{:error, type,
  # message}`, `{:error, type, message, status}` or the failure with a map
  # of what the error carries.
  defp stops?({:respond, %{status: status}, %{}}) when status in 100..599, do: true

  # A Return ends the walk with a value (`Plugins.Return`).
  defp stops?({:return, _value}), do: true

  defp stops?({:error, type, message})
       when (is_atom(type) or is_binary(type)) and is_binary(message),
       do: true

  defp stops?({:error, type, message, status})
       when (is_atom(type) or is_binary(type)) and is_binary(message) and status in 100..599,
       do: true

  # The failure with what the step hands the error (`Runner.Error`): a
  # status or none, and only the keys the contract names.
  defp stops?({:error, type, message, %{} = extra})
       when (is_atom(type) or is_binary(type)) and is_binary(message) do
    status = Map.get(extra, :status)

    keys = [
      :status,
      :target,
      :on_purpose,
      :outputs,
      :header_vars,
      :request,
      :response,
      :outbound_us
    ]

    Map.keys(extra) -- keys == [] and (is_nil(status) or status in 100..599)
  end

  defp stops?(_other), do: false

  # Settings without content: no keys, or only a direction. Every plugin
  # must accept at least one of them; each one it accepts is checked.
  @bare_settings [%{}, %{"direction" => "request"}, %{"direction" => "response"}]

  # A plugin that needs one setting to mean anything gets it here, by
  # plugin id: a Call names the pipeline it runs, a Return its value, a
  # Validate its schema, a Request what it calls, as whom and where the
  # answer goes.
  @fixtures %{
    "call" => [%{"pipeline_id" => "00000000-0000-0000-0000-000000000002"}],
    "for_each" => [
      %{
        "pipeline_id" => "00000000-0000-0000-0000-000000000002",
        "each" => %{"in" => "vars", "name" => "list"}
      }
    ],
    "return" => [%{"value" => "x"}, %{"direction" => "response", "value" => "x"}],
    "store" => [
      %{"operation" => "get", "store" => "s", "key" => "k"},
      %{
        "direction" => "response",
        "operation" => "put",
        "store" => "s",
        "key" => "k",
        "value" => "v"
      }
    ],
    "validate" => [
      %{"direction" => "request", "schema" => %{"type" => "object"}},
      %{"direction" => "response", "schema" => %{"type" => "object"}}
    ],
    "request" => [
      %{
        "url" => "https://service.example/x",
        "target" => %{"in" => "vars", "name" => "x"},
        "proxy_user_id" => "00000000-0000-0000-0000-000000000003"
      }
    ]
  }

  defp bare_opts(plugin) do
    settings = @bare_settings ++ Map.get(@fixtures, plugin.__plugin__().id, [])
    for settings <- settings, {:ok, opts} <- [call(plugin, :init, [settings])], do: opts
  end

  test "the registry lists the built-in plugins" do
    ids = Enum.map(Plugins.all(), & &1.__plugin__().id)
    assert "rewrite" in ids
    assert "transform" in ids
    assert "map" in ids
    assert "script" in ids
    assert "configuration" in ids
    assert "validate" in ids
    refute "request_transform" in ids
    refute "response_transform" in ids
  end

  test "Configuration and Authorize stand on the request side only, the pivots at the pivot; every other plugin anywhere" do
    for plugin <- Plugins.all() do
      expected =
        case plugin.__plugin__().id do
          id when id in ["configuration", "authorize"] -> [:request]
          pivot when pivot in ["continue", "upstream"] -> [:pivot]
          _other -> [:request, :response, :on_error]
        end

      assert plugin.sides() == expected, inspect(plugin)
    end
  end

  test "plugin ids are unique" do
    ids = Enum.map(Plugins.all(), & &1.__plugin__().id)
    assert ids == Enum.uniq(ids)
  end

  defmodule Silent do
    @moduledoc false
    use AlterneraProxy.Plugin, id: "contract_silent", name: "Silent", description: "Says nothing."
    def init(settings), do: {:ok, settings}
    def editor, do: __MODULE__
    def describe(_settings), do: "silent"
  end

  test "a plugin that does not say whether it streams holds the body" do
    assert AlterneraProxy.Plugin.streams(Silent, %{}) == {:holds, "not streamable"}
  end

  test "fetch/1 finds each plugin by id and refuses an unknown one" do
    for plugin <- Plugins.all() do
      assert {:ok, ^plugin} = Plugins.fetch(plugin.__plugin__().id)
    end

    assert :error = Plugins.fetch("no-such-plugin")
  end

  for plugin <- AlterneraProxy.Plugins.all() do
    @plugin plugin
    describe inspect(plugin) do
      test "declares an id, a name and a description" do
        meta = call(@plugin, :__plugin__, [])
        assert is_binary(meta.id) and meta.id != ""
        assert is_binary(meta.name) and meta.name != ""
        assert is_binary(meta.description) and meta.description != ""
        assert is_nil(meta.feature) or is_atom(meta.feature)
      end

      test "bare settings prepare into plain data that survives a round trip through source" do
        assert [_ | _] = all = bare_opts(@plugin)

        for opts <- all do
          source = inspect(opts, limit: :infinity, printable_limit: :infinity)
          assert {^opts, _binding} = Code.eval_string(source)
        end
      end

      test "garbage settings are refused with messages, never a raise" do
        for garbage <- [%{"no-such-setting" => 1}, %{"request" => "x", "timeout_ms" => "x"}] do
          assert {:error, [message | _]} = call(@plugin, :init, [garbage])
          assert is_binary(message)
        end
      end

      test "requirements name only phases the plugin exports" do
        for opts <- bare_opts(@plugin), phase <- call(@plugin, :requirements, [opts]) do
          assert phase in [:request, :response, :request_body, :response_body]
          assert function_exported?(@plugin, phase, 3)
        end
      end

      test "each exported phase returns the declared shape" do
        for opts <- bare_opts(@plugin), do: phases_return_declared_shapes(@plugin, opts)
      end

      test "describes its settings as well-formed plain data, one entry per key" do
        fields = call(@plugin, :settings_schema, [])
        assert is_list(fields)
        keys = Enum.map(fields, & &1.key)
        assert keys == Enum.uniq(keys)
        Enum.each(fields, &assert_schema_field/1)
      end

      test "names an editor module and describes a step" do
        assert is_atom(call(@plugin, :editor, []))
        assert is_binary(call(@plugin, :describe, [%{}]))
      end

      # `AlterneraProxy.Plugin.streams/2` answers for every plugin, through
      # the default `{:holds, "not streamable"}` when it says nothing.
      test "says whether a step streams, and a streaming one exports its filter" do
        for opts <- bare_opts(@plugin) do
          case AlterneraProxy.Plugin.streams(@plugin, opts) do
            true ->
              assert function_exported?(@plugin, :stream_init, 2)
              assert function_exported?(@plugin, :stream_chunk, 2)
              assert function_exported?(@plugin, :stream_finish, 1)

            {:holds, reason} ->
              assert is_binary(reason) and reason != ""
          end
        end
      end

      test "names the sides it may stand on, a non-empty subset of the four" do
        sides = call(@plugin, :sides, [])
        assert is_list(sides) and sides != []
        assert sides -- [:request, :response, :on_error, :pivot] == []
        assert sides == Enum.uniq(sides)
      end
    end
  end

  @field_keys [:key, :type, :required, :description, :values, :aliases, :range, :item]

  defp assert_schema_field(field) do
    assert Map.keys(field) -- @field_keys == [], inspect(field)
    assert is_binary(field.key) and field.key != ""
    assert is_boolean(field.required)
    assert is_binary(field.description) and field.description != "", field.key

    assert_field_type(field)
  end

  defp assert_field_type(%{type: :enum} = field) do
    assert [_ | _] = field.values
    assert Enum.all?(field.values, &is_binary/1)
    assert Enum.all?(Map.get(field, :aliases, %{}), fn {_alias, v} -> v in field.values end)
  end

  defp assert_field_type(%{type: :integer, range: {min, max}}) do
    assert is_integer(min) and is_integer(max) and min <= max
  end

  defp assert_field_type(%{type: :list, item: :string}), do: :ok

  defp assert_field_type(%{type: :list, item: %{fields: [_ | _] = fields}}) do
    keys = Enum.map(fields, & &1.key)
    assert keys == Enum.uniq(keys)
    Enum.each(fields, &assert_schema_field/1)
  end

  defp assert_field_type(%{type: :list, item: %{tag: tag, variants: [_ | _] = variants}}) do
    assert is_binary(tag)
    values = Enum.map(variants, & &1.value)
    assert values == Enum.uniq(values)

    for variant <- variants do
      assert is_binary(variant.description) and variant.description != ""
      Enum.each(variant.fields, &assert_schema_field/1)
    end
  end

  defp assert_field_type(field),
    do: assert(field.type in [:string, :boolean, :map], inspect(field))

  # A phase is called whether or not the settings ask for it: each must
  # keep the contract either way.
  defp phases_return_declared_shapes(plugin, opts) do
    request = %{method: "GET", host: "example.com", url: "http://example.com/", headers: %{}}

    if function_exported?(plugin, :request, 3) do
      assert cont?(call(plugin, :request, [request, opts, @context]))
    end

    if function_exported?(plugin, :response, 3) do
      response = %{status: 200, headers: %{}, body: ""}
      assert cont?(call(plugin, :response, [response, opts, %{@context | phase: :response}]))
    end

    for {phase, fun} <- [request_body: :request_body, response_body: :response_body],
        function_exported?(plugin, fun, 3) do
      result = apply(plugin, fun, ["body", opts, %{@context | phase: phase}])

      assert match?({:ok, b, %{}} when is_binary(b), result) or
               match?({:ok, b, %{}, %{}} when is_binary(b), result) or
               match?({:skip, _}, result) or stops?(result)
    end
  end
end
