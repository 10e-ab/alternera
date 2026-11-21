defmodule AlterneraProxy.PluginWasmFramework.Test do
  @moduledoc """
  The contract a language plugin keeps, as ExUnit tests, the way the SDK's
  `plugin_contract/2` checks a plugin. The plugin gives, in its own
  language, the source for each named scenario; the kit runs each through
  the step with the SDK's test host (`Plugin.Test`) and checks the result.

      defmodule AlterneraProxy.Plugins.JavaScriptContractTest do
        use ExUnit.Case, async: true
        use AlterneraProxy.PluginWasmFramework.Test

        language_contract(AlterneraProxy.Plugins.JavaScript,
          sources: %{
            body_unchanged: "return req.body.read()",
            ...
          }
        )
      end

  A scenario with no source fails, so the list is the contract; one a
  plugin cannot keep goes under `skip:` with the reason, and the test
  says so. Grow this list rather than writing per-language one-offs.

  ## The scenarios

  Each names what the script does and what the kit then checks. A
  request step runs on the body `"kit body"` unless the scenario says
  otherwise; "returns" means the script's returned value.

  | Scenario | The script | The kit checks |
  |---|---|---|
  | `body_unchanged` | returns its request body as it got it | the body stays, nothing is written |
  | `body_changed` | returns its request body with `" changed"` appended | the body is `"kit body changed"` |
  | `nothing` | returns nothing | the step skips |
  | `read_header` | returns the request header `x-kit` | `"from header"`, written to the variable `got` |
  | `read_query` | returns the query parameter `kit` | `"from query"`, to `got` |
  | `read_var` | returns the variable `kit` | `"from var"`, to `got` |
  | `read_input` | returns the input `kit` | `"from input"`, to `got` |
  | `content_type` | a response step: returns `{"kit":true}` with the content type `application/json` | the body and its `Content-Type` |
  | `two_outputs` | sets the outputs `a` to 1 and `b` to `"two"`, returns nothing | the `outputs` output |
  | `store_put_get` | puts `"stored"` under `k` in the store `kit`, gets it back and returns it | `"stored"` |
  | `secret_store_scrub` | gets `k` from the secret store `kitsecret` and fails with the type `kit_failure` and the message `"saw "` followed by the value | the message is scrubbed |
  | `tenant_var` | returns the tenant variable `kit_var` | `"plain value"` |
  | `tenant_secret` | returns the tenant secret `kit_secret` | its reference, `{{secret.kit_secret}}`, never the value |
  | `pipeline_call` | calls `kit_callee` with the input `n` = 1 and returns its result | the call and `"callee result"` |
  | `pipeline_call_failure` | calls `kit_missing` and does not handle the failure | the step fails with the callee's type, `pipeline_not_found` |
  | `fail` | fails with the type `kit_failure`, the status 418 and the message `"on purpose"` | that error, on purpose |
  | `syntax_error` | a source whose line 2 does not compile | the save is refused, naming line 2 |
  | `runtime_error` | raises an error on line 3 | `script_error`, naming line 3 |
  | `endless_loop` | loops forever | `timeout` |
  | `allocation_loop` | allocates until memory runs out (Flat 8 MiB) | `memory_limit` |
  | `allocation_loop_caught` | the same, catching the error it gets and returning `"survived"` | still `memory_limit` |
  | `global_fresh` | returns `"reused"` when a global it sets is already set, else sets it and returns `"fresh"` | `"fresh"` on two runs in a row |
  """

  alias AlterneraProxy.Plugin.Provisional.Store
  alias AlterneraProxy.Plugin.Test, as: PluginTest

  @scenarios [
    :body_unchanged,
    :body_changed,
    :nothing,
    :read_header,
    :read_query,
    :read_var,
    :read_input,
    :content_type,
    :two_outputs,
    :store_put_get,
    :secret_store_scrub,
    :tenant_var,
    :tenant_secret,
    :pipeline_call,
    :pipeline_call_failure,
    :fail,
    :syntax_error,
    :runtime_error,
    :endless_loop,
    :allocation_loop,
    :allocation_loop_caught,
    :global_fresh
  ]

  @tenant "kit-tenant"
  @body "kit body"
  @got %{"in" => "vars", "name" => "got"}

  @doc "The scenarios, in order."
  @spec scenarios() :: [atom()]
  def scenarios, do: @scenarios

  defmacro __using__(_opts) do
    quote do
      import AlterneraProxy.PluginWasmFramework.Test, only: [language_contract: 2]
    end
  end

  @doc """
  One test per scenario for `plugin`. `sources:` maps a scenario to its
  source; `skip:` maps a scenario the plugin cannot keep to the reason.
  """
  defmacro language_contract(plugin, opts) do
    quote bind_quoted: [plugin: plugin, opts: opts] do
      sources = Map.new(Keyword.get(opts, :sources, %{}))
      skips = Map.new(Keyword.get(opts, :skip, %{}))

      for scenario <- AlterneraProxy.PluginWasmFramework.Test.scenarios() do
        source = Map.get(sources, scenario)
        reason = Map.get(skips, scenario)

        if reason do
          @tag skip: "#{scenario}: #{reason}"
        end

        @kit_plugin plugin
        @kit_scenario scenario
        @kit_source source
        cond do
          reason ->
            test "#{inspect(plugin)} keeps the language contract: #{scenario}" do
              :ok
            end

          is_nil(source) ->
            test "#{inspect(plugin)} keeps the language contract: #{scenario}" do
              flunk(
                "no source for #{@kit_scenario}: give one in sources:, or skip it with a reason"
              )
            end

          true ->
            test "#{inspect(plugin)} keeps the language contract: #{scenario}" do
              case AlterneraProxy.PluginWasmFramework.Test.check(
                     @kit_plugin,
                     @kit_scenario,
                     @kit_source
                   ) do
                :ok -> :ok
                {:fail, message} -> flunk(message)
              end
            end
        end
      end
    end
  end

  @doc "Runs one scenario's source and checks it: `:ok` or `{:fail, why}`."
  @spec check(module(), atom(), String.t() | nil) :: :ok | {:fail, String.t()}
  def check(_plugin, scenario, nil),
    do: {:fail, "no source for #{scenario}: give one in sources:, or skip it with a reason"}

  def check(plugin, :body_unchanged, source) do
    case body_run(plugin, source) do
      {:ok, @body, _summary, %{writes: []}} -> :ok
      {:ok, @body, _summary} -> :ok
      other -> unexpected("the body as it was, nothing written", other)
    end
  end

  def check(plugin, :body_changed, source) do
    expect_body(body_run(plugin, source), :request_body, "kit body changed")
  end

  def check(plugin, :nothing, source) do
    case body_run(plugin, source) do
      {:skip, _reason} -> :ok
      other -> unexpected("a skip", other)
    end
  end

  def check(plugin, :read_header, source),
    do:
      expect_got(head_run(plugin, source, %{headers: [{"x-kit", "from header"}]}), "from header")

  def check(plugin, :read_query, source),
    do: expect_got(head_run(plugin, source, %{query_string: "kit=from%20query"}), "from query")

  def check(plugin, :read_var, source),
    do: expect_got(head_run(plugin, source, %{}, %{vars: %{"kit" => "from var"}}), "from var")

  def check(plugin, :read_input, source),
    do:
      expect_got(head_run(plugin, source, %{}, %{input: %{"kit" => "from input"}}), "from input")

  def check(plugin, :content_type, source) do
    step = PluginTest.step!(plugin, %{"direction" => "response", "source" => source})

    case PluginTest.run_step(step, :response_body, "old", context(:response_body)) do
      {:ok, _body, _summary, %{content_type: "application/json", writes: writes}} ->
        if Enum.any?(writes, &match?({%{in: :response_body}, ~s({"kit":true})}, &1)),
          do: :ok,
          else: unexpected(~s(the body {"kit":true}), writes)

      other ->
        unexpected("a JSON body with its content type", other)
    end
  end

  def check(plugin, :two_outputs, source) do
    case body_run(plugin, source) do
      {:ok, _body, _summary, %{values: %{"outputs" => %{"a" => 1, "b" => "two"}}}} -> :ok
      other -> unexpected(~s(outputs a = 1 and b = "two"), other)
    end
  end

  def check(plugin, :store_put_get, source),
    do: expect_body(body_run(plugin, source), :request_body, "stored")

  def check(plugin, :secret_store_scrub, source) do
    :ok = PluginTest.secret_store(@tenant, "kitsecret")

    :ok =
      Store.put(@tenant, "kitsecret", "k", "hidden-value", [])

    case body_run(plugin, source) do
      {:error, "kit_failure", message, _extra} -> scrubbed(message)
      {:error, "kit_failure", message} -> scrubbed(message)
      other -> unexpected("a kit_failure with a scrubbed message", other)
    end
  end

  def check(plugin, :tenant_var, source) do
    run = body_run(plugin, source, %{tenant_vars: %{"kit_var" => "plain value"}})
    expect_body(run, :request_body, "plain value")
  end

  def check(plugin, :tenant_secret, source) do
    :ok = PluginTest.stub_tenant_vars(%{"secret.kit_secret" => "the secret value"})
    expect_body(body_run(plugin, source), :request_body, "{{secret.kit_secret}}")
  end

  def check(plugin, :pipeline_call, source) do
    parent = self()

    run = fn target, state, _time_left ->
      send(parent, {:kit_called, target})
      {{:ok, %{view: %{}, current: @body, result: "callee result"}}, state}
    end

    result = body_run(plugin, source, %{call_pipeline: %{run: run, state: nil}})

    receive do
      {:kit_called, {"kit_callee", %{"n" => 1}}} ->
        expect_body(result, :request_body, "callee result")

      {:kit_called, other} ->
        unexpected(~s(a call of kit_callee with n = 1), other)
    after
      0 -> unexpected("a call of kit_callee", result)
    end
  end

  def check(plugin, :pipeline_call_failure, source) do
    run = fn {name, _inputs}, state, _time_left ->
      {{:error, "pipeline_not_found", "no pipeline #{name}"}, state}
    end

    case body_run(plugin, source, %{call_pipeline: %{run: run, state: nil}}) do
      {:error, "pipeline_not_found", _message} -> :ok
      {:error, "pipeline_not_found", _message, _extra} -> :ok
      other -> unexpected("the step failed with pipeline_not_found", other)
    end
  end

  def check(plugin, :fail, source) do
    case body_run(plugin, source) do
      {:error, "kit_failure", "on purpose", %{status: 418, on_purpose: true}} -> :ok
      other -> unexpected("kit_failure, 418, on purpose", other)
    end
  end

  def check(plugin, :syntax_error, source) do
    case plugin.init(%{"direction" => "request", "source" => source}) do
      {:error, messages} ->
        if Enum.any?(messages, &String.contains?(&1, "line 2")),
          do: :ok,
          else: unexpected("a refusal naming line 2", messages)

      other ->
        unexpected("a refused save", other)
    end
  end

  def check(plugin, :runtime_error, source) do
    case body_run(plugin, source) do
      {:error, type, "line 3: " <> _rest} when type in [:script_error, "script_error"] -> :ok
      other -> unexpected("script_error naming line 3", other)
    end
  end

  def check(plugin, :endless_loop, source) do
    case body_run(plugin, source, %{time_left_ms: 400}) do
      {:error, type, _message} when type in [:timeout, "timeout"] -> :ok
      other -> unexpected("timeout", other)
    end
  end

  def check(plugin, scenario, source)
      when scenario in [:allocation_loop, :allocation_loop_caught] do
    settings = %{"memory_limit" => %{"mode" => "flat", "mib" => 8}}

    case body_run(plugin, source, %{}, settings) do
      {:error, type, _message} when type in [:memory_limit, "memory_limit"] -> :ok
      other -> unexpected("memory_limit", other)
    end
  end

  def check(plugin, :global_fresh, source) do
    first = body_run(plugin, source)
    second = body_run(plugin, source)

    with :ok <- expect_body(first, :request_body, "fresh") do
      expect_body(second, :request_body, "fresh")
    end
  end

  def check(_plugin, scenario, _source), do: {:fail, "unknown scenario #{inspect(scenario)}"}

  ## Running

  defp body_run(plugin, source, context \\ %{}, settings \\ %{}) do
    settings = Map.merge(%{"direction" => "request", "source" => source}, settings)
    step = PluginTest.step!(plugin, settings)
    PluginTest.run_step(step, :request_body, @body, context(:request_body, context))
  end

  defp head_run(plugin, source, head, view \\ %{}) do
    settings = %{
      "direction" => "request",
      "source" => source,
      "reads_body" => false,
      "target" => @got
    }

    step = PluginTest.step!(plugin, settings)
    head = Map.merge(%{method: "GET", path: "/kit", headers: [], query_string: ""}, head)
    context = context(:request)
    context = %{context | view: Map.merge(context.view, view)}
    PluginTest.run_step(step, :request, head, context)
  end

  defp context(phase, overrides \\ %{}) do
    PluginTest.context(
      Map.merge(
        %{phase: phase, side: PluginTest.side_of(phase), tenant_id: @tenant, tenant_vars: %{}},
        overrides
      )
    )
  end

  ## Checking

  defp expect_body({:ok, _body, _summary, %{writes: writes}} = result, phase, expected) do
    if Enum.any?(writes, &match?({%{in: ^phase, path: nil}, ^expected}, &1)),
      do: :ok,
      else: unexpected("the body #{inspect(expected)}", result)
  end

  defp expect_body(other, _phase, expected),
    do: unexpected("the body #{inspect(expected)}", other)

  defp expect_got({:cont, _head, %{writes: writes}} = result, expected) do
    if Enum.any?(writes, &match?({%{in: :vars, name: "got"}, ^expected}, &1)),
      do: :ok,
      else: unexpected("the variable got = #{inspect(expected)}", result)
  end

  defp expect_got(other, expected),
    do: unexpected("the variable got = #{inspect(expected)}", other)

  defp scrubbed(message) do
    if String.contains?(message, "hidden-value"),
      do: {:fail, "the message holds the secret value: #{message}"},
      else: :ok
  end

  defp unexpected(expected, got),
    do: {:fail, "expected #{expected}, got #{inspect(got, pretty: true, limit: 20)}"}
end
