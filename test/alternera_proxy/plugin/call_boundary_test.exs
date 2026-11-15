defmodule AlterneraProxy.Plugin.CallBoundaryTest do
  @moduledoc """
  The plugin model's boundary (`Plugin.CallAdapter`, `Plugin.Inputs`,
  `Plugin.Signature`): only the documented results of `call/3` reach the
  runner, every returned write is checked against the signature in every
  mode, a template resolves by its settings path and its secrecy, and a
  plugin's own `signature/2` may only add.

  The plugins here are this file's own: each `call/3` answers what the
  test puts in the process dictionary under `:boundary_result`.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Inputs
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Provisional.Analysis
  alias AlterneraProxy.Plugin.Signature

  defmodule Echo do
    @moduledoc false
    # A request step writing a variable: `call/3` answers what the test set.
    use AlterneraProxy.Plugin,
      id: "boundary_echo",
      name: "Boundary echo",
      description: "Answers what the test set.",
      feature: nil,
      refuses: %{"busy" => 503}

    @impl true
    def settings_schema do
      [
        Map.put(Location.schema_field("to", "Where."), :role, :target),
        %{key: "value", type: :string, role: :template, required: false, description: "Text."},
        %{
          key: "shown",
          type: :string,
          role: :template,
          secrecy: :plain,
          required: false,
          description: "Text a client sees."
        }
      ]
    end

    @impl true
    def init(settings), do: {:ok, settings}

    @impl true
    def call(inputs, _opts, _context) do
      case Process.get(:boundary_result) do
        fun when is_function(fun, 1) -> fun.(inputs)
        result -> result
      end
    end

    @impl true
    def describe(_settings), do: "Echo"

    @impl true
    def editor, do: nil
  end

  defmodule AnyHeader do
    @moduledoc false
    # Writes a request header it can name only at run time: a part entry.
    use AlterneraProxy.Plugin,
      id: "boundary_any_header",
      name: "Boundary any header",
      description: "Writes a header named at run time.",
      feature: nil

    @impl true
    def settings_schema, do: []

    @impl true
    def init(settings), do: {:ok, settings}

    @impl true
    def signature(_settings, derived),
      do: %{
        derived
        | writes: derived.writes ++ [Signature.part_entry(:request_headers)],
          direction: derived.direction
      }

    @impl true
    def call(_inputs, _opts, _context), do: Process.get(:boundary_result)

    @impl true
    def describe(_settings), do: "Any header"

    @impl true
    def editor, do: nil
  end

  defmodule Dropping do
    @moduledoc false
    # A `signature/2` that removes what the schema declares.
    use AlterneraProxy.Plugin,
      id: "boundary_dropping",
      name: "Boundary dropping",
      description: "Breaks the signature rule.",
      feature: nil

    @impl true
    def settings_schema,
      do: [Map.put(Location.schema_field("to", "Where."), :role, :target)]

    @impl true
    def init(settings), do: {:ok, settings}

    @impl true
    def signature(_settings, derived), do: %{derived | writes: []}

    @impl true
    def call(_inputs, _opts, _context), do: {:ok, []}

    @impl true
    def describe(_settings), do: "Dropping"

    @impl true
    def editor, do: nil
  end

  @settings %{"to" => %{"in" => "vars", "name" => "a"}, "value" => "v", "shown" => "s"}

  defp run(module \\ Echo, result, settings \\ @settings, phase \\ :request) do
    Process.put(:boundary_result, result)
    extras = CallAdapter.extras(module, settings)
    view = %{Location.empty_view() | request: %{headers: %{}, url: "http://a.test/"}}

    CallAdapter.run(module, :request, %{headers: %{}}, settings, extras, %{
      view: view,
      phase: phase
    })
  end

  defp loc(settings) do
    {:ok, location} = Location.parse(settings)
    location
  end

  describe "the results that pass" do
    test "writes the signature declares, an answer, a skip, a return and a failure" do
      to = loc(%{"in" => "vars", "name" => "a"})

      assert {:cont, _message, %{writes: [{^to, 1}]}} = run({:ok, [{to, 1}]})
      assert {:cont, _message, %{summary: %{n: 1}}} = run({:ok, [], %{n: 1}})
      assert {:respond, %{status: 200}, %{writes: []}} = run({:respond, %{status: 200}, []})
      assert {:skip, "nothing"} = run({:skip, "nothing"})
      assert {:return, 3} = run({:return, 3})
      assert {:error, "bad", "no"} = run({:error, "bad", "no"})
      assert {:error, "bad", "no", %{status: 418}} = run({:error, "bad", "no", %{status: 418}})
      assert {:error, "busy", "later", %{status: 503}} = run({:refuse, "busy", "later", 10})
    end

    test "directives in the request head, beside outputs or alone, every key the model lists" do
      directives = Map.new(CallAdapter.directive_keys(), &{&1, true})

      assert {:cont, _message, %{directives: ^directives, writes: [], summary: %{}}} =
               run({:ok, [], %{}, %{directives: directives}})

      assert {:cont, _message, %{directives: %{redact_headers: ["x"]}, values: %{}}} =
               run({:ok, [], %{}, %{directives: %{redact_headers: ["x"]}, outputs: %{}}})

      assert length(CallAdapter.directive_keys()) == 17
    end
  end

  describe "the scratch handed back (`{:ok, inputs}`)" do
    defp written(inputs, to, value) do
      {:ok, inputs} = Inputs.with_write(inputs, to, value)
      inputs
    end

    test "its writes are the scratch's, in order, and its view is for the runner to adopt" do
      to = loc(%{"in" => "vars", "name" => "a"})

      assert {:cont, _message, %{writes: [{^to, "x"}, {^to, "y"}], scratch: {view, log}}} =
               run(&{:ok, &1 |> written(to, "x") |> written(to, "y")})

      assert view.vars == %{"a" => "y"}
      assert [{^to, "x", %{vars: before}}, {^to, "y", %{vars: %{"a" => "x"}}}] = log
      assert before == %{}

      assert {:cont, _message, %{summary: %{n: 1}, writes: [{^to, "x"}], scratch: {_view, _log}}} =
               run(&{:ok, written(&1, to, "x"), %{n: 1}})
    end

    test "a nil write changes nothing and is not logged, as a returned nil write is skipped" do
      to = loc(%{"in" => "vars", "name" => "a"})

      assert {:cont, _message, %{writes: [{^to, "x"}], scratch: {view, [_one]}}} =
               run(&{:ok, &1 |> written(to, "x") |> written(to, nil)})

      assert view.vars == %{"a" => "x"}
      assert {:cont, _message, out} = run(&{:ok, written(&1, to, nil)})
      assert Map.get(out, :writes, []) == []
    end

    test "a step given no view has its writes written, not its scratch adopted" do
      to = loc(%{"in" => "vars", "name" => "a"})
      Process.put(:boundary_result, &{:ok, written(&1, to, "x")})
      extras = CallAdapter.extras(Echo, @settings)

      result =
        CallAdapter.run(Echo, :request, %{headers: %{}}, @settings, extras, %{phase: :request})

      assert {:cont, _message, %{writes: [{^to, "x"}]} = out} = result
      refute Map.has_key?(out, :scratch)
    end

    test "the scratch holds a variable to the cap the view carries, and to none without one" do
      to = loc(%{"in" => "vars", "name" => "a"})
      big = String.duplicate("x", 100)
      capped = Map.put(Location.empty_view(), :limits, %{var_bytes: 50})
      signature = CallAdapter.extras(Echo, @settings).signature

      assert {:error, _reason} = Inputs.with_write(Inputs.new(capped, signature), to, big)
      assert {:ok, _inputs} = Inputs.with_write(Inputs.new(nil, signature), to, big)
    end
  end

  describe "the results that fail invalid_result, logged" do
    setup do
      # config/test.exs silences the logger; the log line is the contract.
      Logger.put_module_level(CallAdapter, :error)
      on_exit(fn -> Logger.delete_module_level(CallAdapter) end)
    end

    test "an undocumented result" do
      log =
        capture_log(fn ->
          assert {:error, "invalid_result", message} = run({:cont, %{secret: "s3cr3t"}})
          assert message =~ "2-tuple tagged :cont"
          refute message =~ "s3cr3t"
        end)

      assert log =~ "Boundary"
      assert log =~ "invalid result"
      refute log =~ "s3cr3t"
    end

    test "a hold from a plugin without leave/3, a summary that is no map" do
      capture_log(fn ->
        assert {:error, "invalid_result", _} = run({:hold, :x})
        assert {:error, "invalid_result", _} = run({:ok, [], :summary})
      end)
    end

    test "a failure's map with a key the model does not list, or a status out of range" do
      capture_log(fn ->
        assert {:error, "invalid_result", message} =
                 run({:error, "bad", "no", %{status: 400, headers: []}})

        assert message =~ ":headers"
        assert {:error, "invalid_result", _} = run({:error, "bad", "no", %{status: 99}})
        assert {:error, "invalid_result", _} = run({:error, "bad", "no", 404})
        assert {:error, "invalid_result", _} = run({:error, "bad", "no", %{target: 1}})
        assert {:error, "invalid_result", _} = run({:error, "bad", "no", %{on_purpose: false}})
        assert {:error, "invalid_result", _} = run({:error, "bad", "no", %{summary: [1]}})
      end)

      assert {:error, "bad", "no", %{summary: %{trace: []}}} =
               run({:error, "bad", "no", %{summary: %{trace: []}}})

      assert {:error, "bad", "no", %{target: "q", on_purpose: true}} =
               run({:error, "bad", "no", %{target: "q", on_purpose: true}})

      assert CallAdapter.failure_keys() == [
               :status,
               :outputs,
               :target,
               :on_purpose,
               :outbound_us,
               :header_vars,
               :request,
               :response,
               :calls,
               :retry_after_ms,
               :summary
             ]
    end

    # The step registers no outputs (`outputs/0`), so any name is unknown.
    test "outputs the step does not register, or that are no map" do
      capture_log(fn ->
        assert {:error, "invalid_result", message} =
                 run({:ok, [], %{}, %{outputs: %{"nope" => 1}}})

        assert message =~ ~s("nope")
        assert message =~ "does not register"

        assert {:error, "invalid_result", _} = run({:ok, [], %{}, %{outputs: %{}, other: 1}})
        assert {:error, "invalid_result", _} = run({:ok, [], %{}, %{outputs: [1]}})

        assert {:error, "invalid_result", message} =
                 run({:error, "bad", "no", %{status: 400, outputs: [1]}})

        assert message =~ "a failure's outputs are a map"

        assert {:error, "invalid_result", _} =
                 run({:error, "bad", "no", %{status: 400, outputs: %{"nope" => 1}}})
      end)
    end

    test "a failure whose outputs no row picks carries none" do
      assert {:error, "bad", "no", extra} =
               run({:error, "bad", "no", %{status: 400, outputs: %{}}})

      assert extra == %{status: 400}
    end

    test "directives of a key the model does not list, that are no map, or outside the request head" do
      capture_log(fn ->
        assert {:error, "invalid_result", message} =
                 run({:ok, [], %{}, %{directives: %{retry: 3}}})

        assert message =~ ":retry"

        assert {:error, "invalid_result", _} =
                 run({:ok, [], %{}, %{directives: %{"timeout_ms" => 1}}})

        assert {:error, "invalid_result", _} = run({:ok, [], %{}, %{directives: [1]}})

        assert {:error, "invalid_result", message} =
                 run(Echo, {:ok, [], %{}, %{directives: %{timeout_ms: 1}}}, @settings, :response)

        assert message =~ "request head only"
      end)
    end

    test "a failure's outbound_us that is no whole number of µs" do
      capture_log(fn ->
        assert {:error, "invalid_result", _} = run({:error, "bad", "no", %{outbound_us: -1}})
        assert {:error, "invalid_result", _} = run({:error, "bad", "no", %{outbound_us: 1.5}})
      end)

      assert {:error, "bad", "no", %{outbound_us: 12}} =
               run({:error, "bad", "no", %{outbound_us: 12}})
    end

    test "a refusal of a type refuses: does not declare" do
      capture_log(fn ->
        assert {:error, "invalid_result", message} = run({:refuse, "other", "no", nil})
        assert message =~ "\"other\""
      end)
    end
  end

  describe "the production write check" do
    setup do
      previous = Application.get_env(:alternera_plugin_sdk, :strict_inputs)
      Application.put_env(:alternera_plugin_sdk, :strict_inputs, false)
      on_exit(fn -> Application.put_env(:alternera_plugin_sdk, :strict_inputs, previous) end)
    end

    test "runs outside strict mode, by kind" do
      other_var = loc(%{"in" => "vars", "name" => "b"})
      header = loc(%{"in" => "request_headers", "name" => "X-A"})

      # Another variable is of a declared kind: only strict mode names it.
      assert {:cont, _message, %{writes: [_]}} = run({:ok, [{other_var, 1}]})

      log =
        capture_log(fn ->
          assert {:error, "invalid_result", message} = run({:ok, [{header, "v"}]})
          assert message =~ "writes no request_headers"
          assert {:error, "invalid_result", _} = run({:ok, [{%{in: :response_status}, 200}]})
          assert {:error, "invalid_result", _} = run({:ok, :not_a_list})
          assert {:error, "invalid_result", _} = run({:ok, [:not_a_pair]})
          assert {:error, "invalid_result", _} = run({:respond, %{status: 200}, [{header, "v"}]})
        end)

      refute log =~ "\"v\""
    end

    test "a part entry is a declaration, never a target" do
      capture_log(fn ->
        assert {:error, "invalid_result", message} =
                 run(AnyHeader, {:ok, [{%{in: :request_headers, name: :any}, "v"}]}, %{})

        assert message =~ "declaration"
      end)

      inputs = Inputs.new(nil, Signature.extend(%Signature{}, %Signature{}) |> elem(1))

      assert {:error, _} =
               Inputs.with_write(inputs, %{in: :request_headers, name: :any}, "v")
    end
  end

  describe "part entries" do
    test "strict mode accepts any write within one, and masking covers the part" do
      header = loc(%{"in" => "request_headers", "name" => "X-From-Profile"})
      assert Inputs.strict?()

      assert {:cont, _message, %{writes: [{^header, "v"}]}} =
               run(AnyHeader, {:ok, [{header, "v"}]}, %{})

      assert AnyHeader.writes(%{}, "request") == [:request_headers]

      capture_log(fn ->
        var = loc(%{"in" => "vars", "name" => "a"})
        assert {:error, "invalid_result", _} = run(AnyHeader, {:ok, [{var, 1}]}, %{})
      end)
    end

    test "a signature/2 may only add" do
      assert_raise ArgumentError, ~r/only add/, fn -> Dropping.__signature__(@settings) end

      derived = %Signature{writes: [Signature.part_entry(:vars)]}
      assert {:error, _} = Signature.extend(derived, %{derived | direction: :response})
      assert {:error, _} = Signature.extend(derived, :nope)

      assert {:error, message} =
               Signature.extend(%Signature{}, %Signature{reads: [Signature.part_entry(:vars)]})

      assert message =~ "whole part"

      assert {:error, _} =
               Signature.extend(%Signature{}, %Signature{
                 writes: [%{location: %{in: :response_status, name: :any}, at: []}]
               })
    end
  end

  describe "resolve/2 by the template's settings path" do
    test "resolves the template at `at`" do
      sig = Echo.__signature__(%{@settings | "value" => "${method}-x"})
      view = %{Location.empty_view() | request: %{method: "GET", headers: %{}}}
      assert Inputs.resolve(Inputs.new(view, sig), ["value"]) == "GET-x"
    end

    test "an `at` the signature holds no template at raises, in every mode" do
      sig = Echo.__signature__(@settings)

      assert_raise ArgumentError, ~r/no template at/, fn ->
        Inputs.resolve(Inputs.new(nil, sig), ["nowhere"])
      end
    end

    test "a :plain template refuses a secret reference, a :secret one does not" do
      sig =
        Echo.__signature__(%{@settings | "value" => "{{secret.K}}", "shown" => "{{secret.K}}"})

      scope = %{
        tenant_id: "t",
        environment: nil,
        values: %{"K" => "s3cr3t"},
        secret_keys: MapSet.new(["K"]),
        token: "token"
      }

      inputs = Inputs.new(Map.put(Location.empty_view(), :tenant_vars, scope), sig)

      assert_raise AlterneraProxy.Plugin.UnresolvedVariableError, ~r/cannot be used here/, fn ->
        Inputs.resolve(inputs, ["shown"])
      end

      assert is_binary(Inputs.resolve(inputs, ["value"]))
    end
  end

  describe "one derivation path" do
    test "CallAdapter.extras/2, templates/1 and writes/2 see the same signature, without on_refusal" do
      settings = Map.put(@settings, "on_refusal", "skip_to_after")
      %{signature: sig, on_refusal: "skip_to_after"} = CallAdapter.extras(Echo, settings)
      assert sig == Echo.__signature__(settings)
      assert Echo.templates(settings) == [{"v", :secret}, {"s", :plain}]
      assert Echo.writes(settings, "request") == [:variables]
    end
  end

  describe "the container form" do
    test "a failure or an undocumented result around an outbound call is an error answer" do
      Process.put(:boundary_result, {:error, "bad", "no"})
      assert {:error, "bad", "no", %{status: 500}} = CallAdapter.enter_all([{Echo, %{}}], %{})

      capture_log(fn ->
        Process.put(:boundary_result, {:ok, [{loc(%{"in" => "vars", "name" => "a"}), 1}]})

        assert {:error, "invalid_result", _, %{status: 500}} =
                 CallAdapter.enter_all([{Echo, %{}}], %{})

        Process.put(:boundary_result, {:refuse, "other", "no", nil})

        assert {:error, "invalid_result", _, %{status: 500}} =
                 CallAdapter.enter_all([{Echo, %{}}], %{})
      end)

      Process.put(:boundary_result, {:refuse, "busy", "later", 5})

      assert {:error, "busy", "later", %{status: 503, retry_after_ms: 5}} =
               CallAdapter.enter_all([{Echo, %{}}], %{})
    end
  end

  describe "the URL reads" do
    @request %{
      method: "POST",
      url: "https://api.test:8443/v1/items?q=1",
      scheme: "https",
      host: "api.test",
      port: 8443,
      path: "/v1/items",
      query_string: "q=1",
      headers: %{}
    }

    defp read(settings, request) do
      Location.read(loc(settings), %{Location.empty_view() | request: request})
    end

    test "the request line as the request stands" do
      assert read(%{"in" => "url"}, @request) == {:ok, "https://api.test:8443/v1/items?q=1"}
      assert read(%{"in" => "url", "name" => "scheme"}, @request) == {:ok, "https"}
      assert read(%{"in" => "url", "name" => "host"}, @request) == {:ok, "api.test"}
      assert read(%{"in" => "url", "name" => "port"}, @request) == {:ok, 8443}
      assert read(%{"in" => "url", "name" => "path"}, @request) == {:ok, "/v1/items"}
      assert read(%{"in" => "url", "name" => "query"}, @request) == {:ok, "q=1"}
      assert read(%{"in" => "url", "name" => "query"}, %{@request | query_string: ""}) == :missing
      assert read(%{"in" => "method"}, @request) == {:ok, "POST"}
    end

    test "the host alone, after a rewrite left a port on it" do
      rewritten = %{@request | host: "backend:8080", port: 8080}
      assert read(%{"in" => "url", "name" => "host"}, rewritten) == {:ok, "backend"}
      assert read(%{"in" => "url", "name" => "port"}, rewritten) == {:ok, 8080}

      assert read(%{"in" => "url", "name" => "host"}, %{@request | host: "[::1]:8080"}) ==
               {:ok, "::1"}
    end

    test "a request with only its URL is read from the URL" do
      request = %{url: "http://b.test:81/p?x=2", headers: %{}}
      assert read(%{"in" => "url", "name" => "host"}, request) == {:ok, "b.test"}
      assert read(%{"in" => "url", "name" => "port"}, request) == {:ok, 81}
      assert read(%{"in" => "url", "name" => "query"}, request) == {:ok, "x=2"}
    end

    test "upstream.url is the reverse site's upstream, else the URL, never missing" do
      reverse = Map.put(@request, :upstream_url, "http://origin.internal:8080/")

      assert read(%{"in" => "upstream", "name" => "url"}, reverse) ==
               {:ok, "http://origin.internal:8080/"}

      assert read(%{"in" => "upstream", "name" => "url"}, @request) == {:ok, @request.url}
      assert {:error, _} = read(%{"in" => "upstream", "name" => "url"}, nil)
    end

    # The URL is written only by a plugin with `writes_url: true` (the runner
    # checks that) and only on the request; the method and the upstream are
    # read only.
    test "parsed strictly, request side, each kind a masking part" do
      assert {:error, _} = Location.parse(%{"in" => "url", "name" => "fragment"})
      assert {:error, _} = Location.parse(%{"in" => "upstream"})
      assert {:error, _} = Location.parse(%{"in" => "method", "name" => "x"})

      for settings <- [
            %{"in" => "url"},
            %{"in" => "method"},
            %{"in" => "upstream", "name" => "url"}
          ] do
        location = loc(settings)
        assert Location.to_settings(location) == settings
        assert Location.side(location) == :request
        assert :ok = Location.allowed(location, :response, :read)
        assert {:error, _} = Location.allowed(location, :response, :write)
        assert Analysis.location_part(settings["in"]) == :url

        if settings["in"] != "url" do
          assert {:error, _} = Location.allowed(location, :request, :write)
          assert {:error, _} = Location.write(location, "x", Location.empty_view())
        end
      end

      assert :ok = Location.allowed(loc(%{"in" => "url"}), :request, :write)
    end
  end

  test "outer and context writes are variables to masking" do
    assert Analysis.location_part("outer") == :variables
    assert Analysis.location_part("context") == :variables
  end

  test "no reader asks a plugin module for a trait directly; Plugin.CallAdapter does" do
    traits =
      ~w(any_phase? body_required? stoppable? run_in_task? body_handles? exchange? neutral? follows? keeps_request_body? tenant_vars?)

    pattern = ~r/function_exported\?\([^,]+,\s*:(#{Enum.map_join(traits, "|", &Regex.escape/1)}),/

    offenders =
      for path <- Path.wildcard("lib/**/*.ex") ++ Path.wildcard("packages/*/lib/**/*.ex"),
          # The contract kit checks the phase callback itself, which goes
          # with the phases.
          not String.ends_with?(path, "plugin/test/contract.ex"),
          {line, number} <- path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
          Regex.match?(pattern, line),
          do: "#{path}:#{number}"

    assert offenders == []
  end
end
