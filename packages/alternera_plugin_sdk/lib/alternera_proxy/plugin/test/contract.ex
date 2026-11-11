defmodule AlterneraProxy.Plugin.Test.Contract do
  @moduledoc """
  The contract of `AlterneraProxy.Plugin` as ExUnit tests, for a plugin's own
  suite. `plugin_contract/2` writes a `describe` block of tests over the
  predicates of `AlterneraProxy.Plugin.Test`, so a plugin in another Mix
  project is checked the way the proxy checks its built-in ones:

      defmodule MyPlugin.ContractTest do
        use ExUnit.Case, async: true
        use AlterneraProxy.Plugin.Test.Contract

        plugin_contract MyPlugin,
          settings: [%{"direction" => "response", "fields" => []}]
      end

  `settings` lists settings the plugin needs to mean anything, besides the
  bare ones every plugin is tried with (`%{}`, and each direction for a
  directional plugin); every one `init/1` accepts is run through each
  exported phase. `stream_bodies` adds bodies a streaming step is fed to
  check that a skip sends the body as it came.
  """

  defmacro __using__(_opts) do
    quote do
      import AlterneraProxy.Plugin.Test.Contract, only: [plugin_contract: 1, plugin_contract: 2]
    end
  end

  @doc "The contract tests for `plugin`; `settings:` adds settings to try, `stream_bodies:` bodies."
  # The branches and the length credo counts are the bodies of the tests
  # the macro writes, one `describe` of ten; splitting the quote would
  # scatter them.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defmacro plugin_contract(plugin, opts \\ []) do
    settings = Keyword.get(opts, :settings, [])
    stream_bodies = Keyword.get(opts, :stream_bodies, [])

    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote bind_quoted: [plugin: plugin, extra_settings: settings, stream_bodies: stream_bodies] do
      alias AlterneraProxy.Plugin.Error, as: PluginError
      alias AlterneraProxy.Plugin.MigrationGuides, as: PluginMigrationGuides
      alias AlterneraProxy.Plugin.Recipes, as: PluginRecipes
      alias AlterneraProxy.Plugin.Shape, as: PluginShape
      alias AlterneraProxy.Plugin.Test, as: PluginTest

      @contract_plugin plugin
      @contract_settings [%{}, %{"direction" => "request"}, %{"direction" => "response"}] ++
                           extra_settings

      # Bodies a streaming step may well skip, besides the plugin's own.
      @contract_stream_bodies [
                                "",
                                "   ",
                                "<html>not json</html>",
                                ~s({"a": [1, 2]}),
                                ~s(  "text"  ),
                                "[1, 2",
                                ~s([{"a": 1}, {"b": "]"}])
                              ] ++ stream_bodies

      describe "#{inspect(plugin)} keeps the plugin contract:" do
        test "declares an id, a name, a description and the SDK major" do
          meta = PluginTest.call(@contract_plugin, :__plugin__, [])
          assert is_binary(meta.id) and meta.id != ""
          assert is_binary(meta.name) and meta.name != ""
          assert is_binary(meta.description) and meta.description != ""
          assert Map.has_key?(meta, :feature)
          assert meta.sdk == AlterneraProxy.Plugin.sdk_version()
        end

        test "accepts at least one of the settings, each into plain data" do
          accepted =
            for settings <- @contract_settings,
                {:ok, opts, skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])] do
              assert PluginTest.plain_data?(opts), inspect(opts)
              assert is_list(skipped)
              opts
            end

          assert accepted != [], "#{inspect(@contract_plugin)} accepts none of the settings"
        end

        test "refuses garbage settings with messages, never a raise" do
          for garbage <- [%{"no-such-setting" => 1}, %{"request" => "x", "timeout_ms" => "x"}] do
            assert {:error, [message | _]} = PluginTest.call(@contract_plugin, :init, [garbage])
            assert is_binary(message)
          end
        end

        test "requirements name only phases the plugin exports" do
          for settings <- @contract_settings,
              {:ok, opts, _skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])],
              shape = PluginShape.extras(@contract_plugin, settings),
              phase <- PluginShape.requirements(@contract_plugin, opts, shape) do
            assert phase in PluginTest.phases()
            assert PluginShape.phase?(@contract_plugin, phase)
          end
        end

        test "each exported phase returns a shape of the contract" do
          request = %{
            method: "GET",
            host: "example.com",
            url: "http://example.com/",
            headers: %{}
          }

          response = %{status: 200, headers: %{}, body: ""}

          for settings <- @contract_settings,
              {:ok, opts, _skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])] do
            shape = PluginShape.extras(@contract_plugin, settings)

            in_phase =
              &PluginTest.context(%{phase: &1, side: PluginTest.side_of(&1), shape: shape})

            # A plugin of phases is run in every phase it exports; a call/3
            # step in the phases its signature needs, as the runner runs it.
            needs = PluginShape.requirements(@contract_plugin, opts, shape)

            runs? = fn phase ->
              PluginShape.phase?(@contract_plugin, phase) and
                (PluginShape.of(@contract_plugin) == :phases or phase in needs)
            end

            if runs?.(:request) do
              result =
                PluginTest.run(@contract_plugin, :request, request, opts, in_phase.(:request))

              assert PluginTest.head_result?(result), inspect(result)
            end

            if runs?.(:response) do
              result =
                PluginTest.run(@contract_plugin, :response, response, opts, in_phase.(:response))

              assert PluginTest.head_result?(result), inspect(result)
            end

            for phase <- [:request_body, :response_body], runs?.(phase) do
              result = PluginTest.run(@contract_plugin, phase, "body", opts, in_phase.(phase))
              assert PluginTest.body_result?(result), inspect(result)
            end
          end
        end

        test "describes its settings as well-formed plain data, one entry per key" do
          fields = PluginTest.call(@contract_plugin, :settings_schema, [])
          assert is_list(fields)
          keys = Enum.map(fields, & &1.key)
          assert keys == Enum.uniq(keys)

          for field <- fields do
            assert PluginTest.schema_field_problems(field) == []
          end
        end

        test "names an editor and describes a step" do
          case PluginTest.call(@contract_plugin, :editor, []) do
            {:builtin, id} ->
              assert is_atom(id)

            module ->
              assert is_atom(module) and Code.ensure_loaded?(module)

              assert function_exported?(module, :__live__, 0),
                     "#{inspect(module)} is no LiveComponent"

              assert function_exported?(module, :render, 1)
          end

          assert is_binary(PluginTest.call(@contract_plugin, :describe, [%{}]))
        end

        test "stoppable?/1, when exported, answers for empty options too" do
          if function_exported?(@contract_plugin, :stoppable?, 1) do
            bare = PluginTest.call(@contract_plugin, :stoppable?, [%{}])
            assert is_boolean(bare)

            for settings <- @contract_settings,
                {:ok, opts, _skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])],
                do: assert(PluginTest.call(@contract_plugin, :stoppable?, [opts]) == bare)
          end
        end

        test "says whether a step streams, and a streaming one exports its filter" do
          for settings <- @contract_settings,
              {:ok, opts, _skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])] do
            case AlterneraProxy.Plugin.streams(@contract_plugin, opts) do
              true ->
                assert function_exported?(@contract_plugin, :stream_init, 2)
                assert function_exported?(@contract_plugin, :stream_chunk, 2)
                assert function_exported?(@contract_plugin, :stream_finish, 1)

              {:holds, reason} ->
                assert is_binary(reason) and reason != ""
            end
          end
        end

        # A filter that skips must have passed its input on unchanged
        # (`Plugin.BodyFilter`): the held walk sends the body as it came, so
        # a streamed skip that changed a byte would differ from it.
        test "a streaming step that skips sent the body as it came" do
          for settings <- @contract_settings,
              {:ok, opts, _skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])],
              AlterneraProxy.Plugin.streams(@contract_plugin, opts) == true,
              body <- @contract_stream_bodies do
            assert PluginTest.skip_passes_through?(@contract_plugin, opts, body),
                   "a skip changed #{inspect(body)} with #{inspect(settings)}"
          end
        end

        test "raises/1, when exported, names error types or :others" do
          if function_exported?(@contract_plugin, :raises, 1) do
            for settings <- [%{} | @contract_settings] do
              raises = PluginTest.call(@contract_plugin, :raises, [settings])
              assert is_list(raises)

              for type <- raises,
                  do: assert(type == :others or PluginError.valid_type?(type))
            end
          end
        end

        test "a guide topic, a recipes file and a migration guides file, when declared, are text the proxy can serve" do
          guide = PluginTest.call(@contract_plugin, :guide, [])
          assert is_nil(guide) or (is_binary(guide) and String.trim(guide) != "")

          case PluginTest.call(@contract_plugin, :recipes, []) do
            nil -> :ok
            recipes -> assert PluginRecipes.problems(recipes) == []
          end

          case PluginTest.call(@contract_plugin, :migration_guides, []) do
            nil -> :ok
            guides -> assert PluginMigrationGuides.problems(guides) == []
          end
        end

        test "names the sides it may stand on, a non-empty subset of the four" do
          sides = PluginTest.call(@contract_plugin, :sides, [])
          assert is_list(sides) and sides != []
          assert sides -- [:request, :response, :on_error, :pivot] == []
          assert sides == Enum.uniq(sides)
        end
      end
    end
  end
end
