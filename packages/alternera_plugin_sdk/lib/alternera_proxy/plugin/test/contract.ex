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
  directional plugin); every one `init/1` accepts is run in each phase its
  signature needs. `stream_bodies` adds bodies a streaming step is fed to
  check that a skip sends the body as it came.

  `source_contract/2` does the same for a message source
  (`AlterneraProxy.Plugin.Provisional.Source`):

      source_contract MyPlugin.Source,
        plugin: MyPlugin,
        settings: [%{"queue_url" => "https://queue.example/q"}],
        broker: :broker

      # Arranges the broker (a stub, a queue) for `state` and answers the
      # settings to open the source with and the context's overrides.
      def broker(:messages), do: ...  # at least one message waits
      def broker(:empty), do: ...     # none waits
      def broker(:failing), do: ...   # the next receive fails

  `settings` lists settings `source_init/1` accepts. Without `broker` the
  tests that open the source are left out.
  """

  defmacro __using__(_opts) do
    quote do
      import AlterneraProxy.Plugin.Test.Contract,
        only: [plugin_contract: 1, plugin_contract: 2, source_contract: 2]
    end
  end

  @doc "The contract tests for `plugin`; `settings:` adds settings to try, `stream_bodies:` bodies."
  # The branches and the length credo counts are the bodies of the tests
  # the macro writes, one `describe` of thirteen; splitting the quote would
  # scatter them.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defmacro plugin_contract(plugin, opts \\ []) do
    settings = Keyword.get(opts, :settings, [])
    stream_bodies = Keyword.get(opts, :stream_bodies, [])

    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote bind_quoted: [plugin: plugin, extra_settings: settings, stream_bodies: stream_bodies] do
      alias AlterneraProxy.Plugin.CallAdapter, as: PluginCallAdapter
      alias AlterneraProxy.Plugin.Error, as: PluginError
      alias AlterneraProxy.Plugin.MigrationGuides, as: PluginMigrationGuides
      alias AlterneraProxy.Plugin.Recipes, as: PluginRecipes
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

        test "accepts a required configurable field left empty, for a Configuration step to fill" do
          required =
            for %{required: true, key: key} <-
                  AlterneraProxy.Plugin.configurable_fields(@contract_plugin),
                do: key

          for settings <- @contract_settings,
              {:ok, _opts} <- [PluginCallAdapter.init(@contract_plugin, settings)],
              key <- required do
            assert {:ok, _opts} =
                     PluginCallAdapter.init(@contract_plugin, Map.delete(settings, key)),
                   "#{inspect(@contract_plugin)} refuses #{key} empty, which a Configuration step may fill"
          end
        end

        test "prepares the same step whatever a Configuration step fills in" do
          # A filled field must not change what was decided when the
          # pipeline was prepared: what the step reads and writes, the
          # pipelines it calls, the errors it raises. A field that does is
          # `configurable: false`.
          for settings <- @contract_settings,
              {:ok, opts} <- [PluginCallAdapter.init(@contract_plugin, settings)],
              field <- AlterneraProxy.Plugin.configurable_fields(@contract_plugin),
              value <- PluginTest.sample_values(field),
              filled = Map.put(settings, field.key, value),
              {:ok, filled_opts} <- [PluginCallAdapter.init_filled(@contract_plugin, filled)] do
            assert PluginTest.prepared_facts(@contract_plugin, filled, filled_opts) ==
                     PluginTest.prepared_facts(@contract_plugin, settings, opts),
                   "#{inspect(@contract_plugin)}: #{field.key} = #{inspect(value)} changes " <>
                     "what the step reads, writes, calls or raises; mark it configurable: false"
          end
        end

        test "refuses a configuration-only field on the step" do
          for settings <- @contract_settings,
              {:ok, _opts} <- [PluginCallAdapter.init(@contract_plugin, settings)],
              key <- AlterneraProxy.Plugin.configuration_only_keys(@contract_plugin) do
            assert {:error, messages} =
                     PluginCallAdapter.init(@contract_plugin, Map.put(settings, key, "x"))

            assert Enum.any?(messages, &String.contains?(&1, key))
          end
        end

        test "refuses a value that skips the step on the step itself" do
          for settings <- @contract_settings,
              {:ok, _opts} <- [PluginCallAdapter.init(@contract_plugin, settings)],
              {key, values} <- AlterneraProxy.Plugin.skip_values(@contract_plugin),
              value <- values do
            assert {:error, messages} =
                     PluginCallAdapter.init(@contract_plugin, Map.put(settings, key, value))

            assert Enum.any?(messages, &String.contains?(&1, key))
          end
        end

        test "refuses garbage settings with messages, never a raise" do
          for garbage <- [%{"no-such-setting" => 1}, %{"request" => "x", "timeout_ms" => "x"}] do
            assert {:error, [message | _]} = PluginTest.call(@contract_plugin, :init, [garbage])
            assert is_binary(message)
          end
        end

        test "its signature needs only phases a step runs in" do
          for settings <- @contract_settings,
              {:ok, opts, _skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])],
              adapter = PluginCallAdapter.extras(@contract_plugin, settings),
              phase <- PluginCallAdapter.requirements(@contract_plugin, opts, adapter) do
            assert phase in PluginTest.phases()
          end
        end

        test "each phase its signature needs returns a result of the contract" do
          request = %{
            method: "GET",
            host: "example.com",
            url: "http://example.com/",
            headers: %{}
          }

          response = %{status: 200, headers: %{}, body: ""}

          # Settings with a required field left for a Configuration step
          # never run: the runner fails the step `not_configured` first.
          for settings <- @contract_settings,
              PluginTest.configured?(@contract_plugin, settings),
              {:ok, opts, _skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])] do
            adapter = PluginCallAdapter.extras(@contract_plugin, settings)

            in_phase =
              &PluginTest.context(%{phase: &1, side: PluginTest.side_of(&1), adapter: adapter})

            # The step runs in the phases its signature needs, as the runner
            # runs it.
            needs = PluginCallAdapter.requirements(@contract_plugin, opts, adapter)
            runs? = &(&1 in needs)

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

          assert PluginTest.part_skip_problems(@contract_plugin) == []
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

        test "says whether a step streams, and why one holds its body" do
          for settings <- @contract_settings,
              {:ok, opts, _skipped} <- [PluginTest.call(@contract_plugin, :load, [settings])] do
            case AlterneraProxy.Plugin.streams(@contract_plugin, opts) do
              true ->
                assert PluginCallAdapter.streams?(@contract_plugin)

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
              step = %{
                module: @contract_plugin,
                adapter: PluginCallAdapter.extras(@contract_plugin, settings)
              },
              body <- @contract_stream_bodies do
            assert PluginTest.skip_passes_through?(step, opts, body),
                   "a skip changed #{inspect(body)} with #{inspect(settings)}"
          end
        end

        test "raises/1, when exported, names error types, with an answer's status or not, or :others" do
          if function_exported?(@contract_plugin, :raises, 1) do
            for settings <- [%{} | @contract_settings] do
              raises = PluginTest.call(@contract_plugin, :raises, [settings])
              assert is_list(raises)

              for entry <- raises do
                case entry do
                  {type, status} ->
                    assert PluginError.valid_type?(type)

                    assert is_integer(status) and status in 200..599 and
                             status not in [204, 205, 304]

                  type ->
                    assert type == :others or PluginError.valid_type?(type)
                end
              end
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

  @doc """
  The contract tests for the message source `source`: `settings:` (settings
  it accepts, at least one), `plugin:` (the plugin whose `source/0` names
  it), `broker:` (the name of a public function of the test module that
  arranges the broker, see the moduledoc).
  """
  # The branches credo counts are the bodies of the tests the macro writes.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defmacro source_contract(source, opts) do
    settings = Keyword.get(opts, :settings, [])
    plugin = Keyword.get(opts, :plugin)
    broker = Keyword.get(opts, :broker)

    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote bind_quoted: [source: source, settings: settings, plugin: plugin, broker: broker] do
      alias AlterneraProxy.Plugin.Provisional.Source, as: PluginSource
      alias AlterneraProxy.Plugin.Test, as: PluginTest

      @source_contract_source source
      @source_contract_settings settings
      @source_contract_plugin plugin
      @source_contract_broker broker

      describe "#{inspect(source)} keeps the source contract:" do
        if @source_contract_plugin do
          test "its plugin names it as its source" do
            assert PluginSource.of(@source_contract_plugin) == {:ok, @source_contract_source}
          end
        end

        test "exports every callback of a source" do
          assert PluginSource.source?(@source_contract_source)
        end

        test "describes its settings as well-formed plain data, one entry per key" do
          fields = PluginTest.call(@source_contract_source, :source_schema, [])
          assert is_list(fields) and fields != []
          keys = Enum.map(fields, & &1.key)
          assert keys == Enum.uniq(keys)

          for field <- fields, do: assert(PluginTest.schema_field_problems(field) == [])
        end

        test "accepts its settings into plain data, with capabilities of the contract" do
          assert @source_contract_settings != [], "source_contract needs settings: it accepts"

          for settings <- @source_contract_settings do
            assert {:ok, opts} = PluginSource.init(@source_contract_source, settings),
                   "refused #{inspect(settings)}"

            assert PluginTest.plain_data?(opts)
            assert {:ok, _capabilities} = PluginSource.capabilities(@source_contract_source, opts)
          end
        end

        test "refuses garbage, an exchange reference and a secret it does not reveal, with messages" do
          [settings | _] = @source_contract_settings
          reveal = PluginSource.reveal_keys(@source_contract_source)

          text_keys =
            for %{key: key, type: :string} <-
                  PluginTest.call(@source_contract_source, :source_schema, []),
                key not in reveal,
                do: key

          bad =
            ["text", 1, nil, Map.put(settings, "not_a_setting", "x")] ++
              Enum.flat_map(text_keys, fn key ->
                [
                  Map.put(settings, key, "${request.path}"),
                  Map.put(settings, key, "{{secret.SOME_SECRET}}")
                ]
              end)

          for value <- bad do
            assert {:error, [_ | _] = messages} =
                     PluginSource.init(@source_contract_source, value),
                   "accepted #{inspect(value)}"

            assert Enum.all?(messages, &is_binary/1)
          end
        end

        if @source_contract_broker do
          test "receives well-formed messages and settles each verdict" do
            for verdict <-
                  [:ack, {:retry, 0}, {:retry, 5_000}, :reject] ++
                    source_contract_reject_verdicts() do
              {session, module} = source_contract_open(:messages)

              assert {:ok, [_ | _] = messages} = module.receive(session, 10, 1_000, 30_000)
              assert length(messages) <= 10

              for message <- messages do
                assert {:ok, _message} = PluginSource.check_message(message),
                       "not a message: #{inspect(message)}"
              end

              handles = Enum.map(messages, & &1.handle)
              assert {:ok, answers} = module.settle(session, Enum.map(handles, &{&1, verdict}))
              assert Enum.sort(Enum.map(answers, &elem(&1, 0))) == Enum.sort(handles)

              assert Enum.all?(answers, &(elem(&1, 1) == :ok)),
                     "#{inspect(verdict)}: #{inspect(answers)}"

              assert module.close(session, :normal) == :ok
            end
          end

          test "answers an empty receive with no messages" do
            {session, module} = source_contract_open(:empty)
            assert module.receive(session, 10, 0, 30_000) == {:ok, []}
            assert module.close(session, :normal) == :ok
          end

          test "answers a failed receive with an error type and a message, never a raise" do
            {session, module} = source_contract_open(:failing)
            assert {:error, type, message} = module.receive(session, 10, 0, 30_000)
            assert is_binary(type) and is_binary(message)
            assert module.close(session, {:error, type}) == :ok
          end
        end
      end

      if @source_contract_broker do
        # A source that settles a reject itself is asked one with a delay
        # too (`settles_reject`); its capabilities come from the first of
        # the settings it accepts.
        defp source_contract_reject_verdicts do
          [settings | _] = @source_contract_settings
          {:ok, opts} = PluginSource.init(@source_contract_source, settings)

          case PluginSource.capabilities(@source_contract_source, opts) do
            {:ok, %{settles_reject: true}} -> [{:reject, 0}, {:reject, 5_000}]
            _other -> []
          end
        end

        defp source_contract_open(state) do
          module = @source_contract_source
          {settings, overrides} = apply(__MODULE__, @source_contract_broker, [state])
          assert {:ok, opts} = PluginSource.init(module, settings)
          context = PluginTest.source_context(module, overrides)
          assert {:ok, session} = module.open(opts, context)
          {session, module}
        end
      end
    end
  end
end
