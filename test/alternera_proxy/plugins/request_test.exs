defmodule AlterneraProxy.Plugins.RequestTest do
  @moduledoc """
  The Request plugin (FR-040 to FR-057) through the runner, with the
  forward side stubbed (`:forward_call`): its settings, the call it
  builds, the target it writes, the statuses and errors it keeps, its
  retries and redirects, the provisional pass, the preview's dry run, and
  the task the runner stops at the step's time.

  async: false — the stub is installed through the application env.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.BodyMatch
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.Runner.Result
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugins.Request
  alias AlterneraProxy.Proxy.HeldBytesBudget

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    # Answers each call with the next entry of the test's script, telling the
    # test what it was asked.
    @impl true
    def request(call, opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})
      send(test, {:call_opts, opts})

      case Agent.get_and_update(__MODULE__, fn
             [next | rest] -> {next, rest}
             [] -> {{:ok, 200, "{}"}, []}
           end) do
        {:ok, status, body} ->
          {:ok, %{status: status, headers: [], body: body, exchange_id: "call-#{status}"}}

        {:ok, status, body, headers} ->
          {:ok, %{status: status, headers: headers, body: body, exchange_id: "call-#{status}"}}

        {:sleep, ms} ->
          Process.sleep(ms)
          {:ok, %{status: 200, headers: [], body: "late", exchange_id: "late"}}

        # A service that holds the call `ms`, cut off at the call's time as
        # the forward side does.
        {:hold, ms} ->
          if ms > call.timeout_ms do
            Process.sleep(call.timeout_ms)
            {:error, "timeout", "no complete response within the step's timeout"}
          else
            Process.sleep(ms)
            {:ok, %{status: 200, headers: [], body: "held", exchange_id: "held"}}
          end

        # A guard around the step that keeps the call waiting for its turn
        # until the call's time is gone.
        :turn_wait ->
          Process.sleep(call.timeout_ms)
          {:error, "timeout", "the call's time ran out waiting for its turn"}

        :crash ->
          raise "the stub crashed"

        {:error, type, message} ->
          {:error, type, message}
      end
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)
    # Supervised, so the next test's start finds the name free.
    start_supervised!(%{
      id: StubCall,
      start: {Agent, :start_link, [fn -> [] end, [name: StubCall]]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    :ok
  end

  defp script(entries), do: Agent.update(StubCall, fn _ -> entries end)

  defp settings(overrides \\ %{}) do
    Map.merge(
      %{
        "method" => "POST",
        "url" => "https://api.example.com/v2/translate?lang=${var.lang}",
        "headers" => [%{"name" => "Accept", "value" => "application/json"}],
        "target" => %{"in" => "vars", "name" => "result"},
        "proxy_user_id" => @user
      },
      overrides
    )
  end

  defp pipeline(section, settings, identity \\ %{}) do
    step = %{"plugin" => "request", "id" => "call-service", "settings" => settings}

    Map.merge(
      %{id: "p", name: "t", tenant_id: "tenant-1"},
      Runner.prepare(%{section => [step]}, Map.merge(%{tenant_id: "tenant-1"}, identity))
    )
  end

  defp configuration_step(value) do
    %{
      "plugin" => "configuration",
      "id" => "configure",
      "settings" => %{"pipeline_calls_send_traceparent" => value}
    }
  end

  defp configured_pipeline(value, settings) do
    steps = [
      configuration_step(value),
      %{"plugin" => "request", "id" => "call-service", "settings" => settings}
    ]

    prepared = Runner.prepare(%{on_receive: steps}, %{tenant_id: "tenant-1"})
    Map.merge(%{id: "p", name: "t", tenant_id: "tenant-1"}, prepared)
  end

  @request %{
    id: "exchange-1",
    method: "GET",
    url: "http://h/orders",
    path: "/orders",
    headers: %{},
    pipeline_vars: %{"lang" => "sv"}
  }

  defp run(settings, request \\ @request, identity \\ %{}),
    do: Runner.run_request(pipeline(:on_receive, settings, identity), request)

  # The step with `retry`, under a step timeout of `timeout_ms`.
  defp run_within(retry, timeout_ms) do
    pipeline(:on_receive, settings(%{"retry" => retry}))
    |> put_in([:flow, :request, Access.at(0), :timeout_ms], timeout_ms)
    |> Runner.run_request(@request)
  end

  defp vars(%Result{exchange: exchange}), do: exchange.vars

  defp summary(%Result{outcomes: outcomes}) do
    %{summary: summary} = Enum.find(outcomes, &(&1.plugin == "request"))
    summary
  end

  describe "init/1 trace_context" do
    test "defaults to tenant; accepts tenant, send, off; refuses anything else" do
      assert {:ok, %{trace_context: "tenant"}} = Request.init(settings())

      for value <- ~w(tenant send off) do
        assert {:ok, %{trace_context: ^value}} =
                 Request.init(settings(%{"trace_context" => value}))
      end

      assert {:error, [message]} = Request.init(settings(%{"trace_context" => "always"}))
      assert message =~ "trace_context"
    end
  end

  describe "init/1" do
    test "the URL's origin is fixed; the path and query may hold templates" do
      assert {:ok, opts} = Request.init(Map.put(settings(), "direction", "request"))
      assert opts.origin == "https://api.example.com"
      assert opts.path == "/v2/translate?lang=${var.lang}"
      refute opts.follow_redirects
      assert opts.success_statuses == [200..299]

      assert {:error, ["Request: the url's scheme, host and port are fixed" <> _]} =
               Request.init(settings(%{"url" => "https://${var.host}/x"}))

      # A tenant variable may not pick the host either: a secret there would
      # send the value to a host its text chose (046 FR-016).
      for url <- [
            "https://{{API_HOST}}/x",
            "https://api.example.com:{{PORT}}/x",
            "https://{{secret.TOKEN}}.example.com/x"
          ] do
        assert {:error, ["Request: the url's scheme, host and port are fixed" <> _]} =
                 Request.init(settings(%{"url" => url}))
      end

      assert {:error, ["Request: url must be an http:// or https:// URL" <> _]} =
               Request.init(settings(%{"url" => "ftp://h/x"}))

      assert {:error, ["Request: the url carries user:password@" <> _]} =
               Request.init(settings(%{"url" => "https://u:p@api.example.com/x"}))

      assert Request.origin("http://h:8080/a?b=${var.c}") == "http://h:8080"
      assert Request.origin("http://h${var.p}/a") == nil
    end

    test "it refuses framing headers and a missing user, and takes a missing target" do
      assert {:error, ["Request: header Host is the proxy's to set"]} =
               Request.init(settings(%{"headers" => [%{"name" => "Host", "value" => "x"}]}))

      assert {:error, ["Request: proxy_user_id is required" <> _]} =
               Request.init(Map.delete(settings(), "proxy_user_id"))

      # A step without a target is allowed now (spec 056): its targets may
      # be empty, the call made for its side effect alone.
      assert {:ok, %{target: nil, targets: []}} = Request.init(Map.delete(settings(), "target"))
    end

    test "success statuses and the retry group are bounded" do
      assert {:ok, %{success_statuses: [200..204, 304..304, 400..499]}} =
               Request.init(settings(%{"success_statuses" => ["200-204", "304", "4xx"]}))

      assert {:error, ["Request: success status \"2xxx\"" <> _]} =
               Request.init(settings(%{"success_statuses" => ["2xxx"]}))

      assert {:error, ["Request: retry max_attempts is 1 to 5"]} =
               Request.init(settings(%{"retry" => %{"max_attempts" => 9}}))

      assert {:error, ["Request: retry on lists outcomes of" <> _]} =
               Request.init(settings(%{"retry" => %{"on" => ["sometimes"]}}))

      assert {:ok, %{retry: %{attempt_timeout_ms: nil}}} = Request.init(settings())

      assert {:ok, %{retry: %{attempt_timeout_ms: 2_000}}} =
               Request.init(settings(%{"retry" => %{"attempt_timeout_ms" => 2_000}}))

      for bad <- [0, 600_001, "2000", 1.5] do
        assert {:error, ["Request: retry attempt_timeout_ms is 1 to 600000"]} =
                 Request.init(settings(%{"retry" => %{"attempt_timeout_ms" => bad}}))
      end
    end

    test "it is stopped by its timeout and runs in a task of its own" do
      settings = Map.put(settings(), "direction", "request")
      {:ok, opts} = Request.init(settings)
      shape = CallAdapter.extras(Request, settings)

      for flag <- [:stoppable?, :run_in_task?, :body_handles?, :exchange?, :writes_url?],
          do: assert(CallAdapter.flag(Request, flag, opts, shape), "#{flag}")

      assert CallAdapter.requirements(Request, opts, shape) == [:request]

      settings = Map.put(settings, "target", %{"in" => "request_body"})
      {:ok, opts} = Request.init(settings)

      assert CallAdapter.requirements(Request, opts, CallAdapter.extras(Request, settings)) == [
               :request_body
             ]
    end
  end

  describe "the call" do
    test "it calls the forward side as the user and writes the JSON response to the target" do
      script([{:ok, 200, ~s({"text":"hej"})}])
      result = run(settings())

      assert result.status == :cont
      assert Jason.encode!(vars(result)["result"]) == ~s({"text":"hej"})

      assert_received {:called, call}
      assert call.method == "POST"
      assert call.url == "https://api.example.com/v2/translate?lang=sv"
      assert call.headers == [{"Accept", "application/json"}]
      assert call.proxy_user_id == @user
      assert call.tenant_id == "tenant-1"
      assert call.parent_exchange_id == "exchange-1"
      assert call.depth == 1

      assert %{calls: [%{exchange_id: "call-200", status: 200, attempt: 1}], attempts: 1} =
               summary(result)
    end

    test "the call joins the exchange's trace: its own id, or the trace it is in" do
      script([{:ok, 200, "ok"}, {:ok, 200, "ok"}])

      run(settings())
      assert_received {:called, %{trace_id: "exchange-1", trace_flags: nil, tracestate: nil}}

      traced =
        Map.merge(@request, %{trace_id: "trace-1", trace_flags: 1, tracestate: "vendor=abc"})

      run(settings(), traced)

      assert_received {:called,
                       %{trace_id: "trace-1", trace_flags: 1, tracestate: "vendor=abc"} = call}

      assert call.parent_exchange_id == "exchange-1"
    end

    test "the call is made for the exchange's signed-in caller, and for no one without one" do
      script([{:ok, 200, "ok"}, {:ok, 200, "ok"}])

      caller = %{
        method: :api_key,
        proxy_user_id: "caller-1",
        display_name: "Orders app",
        api_key_id: "key-1",
        groups: ["partners"]
      }

      run(settings(), Map.put(@request, :auth_info, caller))
      assert_received {:called, call}

      assert call.on_behalf_of == %{
               method: :api_key,
               proxy_user_id: "caller-1",
               display_name: "Orders app",
               groups: ["partners"]
             }

      run(settings(), Map.put(@request, :auth_info, %{method: :reverse_site}))
      assert_received {:called, %{on_behalf_of: nil}}
    end

    test "trace_context: send and off decide; the default follows the tenant (off)" do
      script([{:ok, 200, "ok"}, {:ok, 200, "ok"}, {:ok, 200, "ok"}])

      run(settings(%{"trace_context" => "send"}))
      assert_received {:called, %{send_traceparent?: true}}

      run(settings(%{"trace_context" => "off"}))
      assert_received {:called, %{send_traceparent?: false}}

      run(settings())
      assert_received {:called, %{send_traceparent?: false}}
    end

    test "a Configuration step before the call replaces the tenant's traceparent setting" do
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      script([{:ok, 200, "ok"}])

      Runner.run_request(configured_pipeline(true, settings()), @request)
      assert_received {:called, %{send_traceparent?: true}}
    end

    test "the Configuration step reaches the pipelines after it" do
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      script([{:ok, 200, "ok"}])

      first = Runner.prepare(%{on_receive: [configuration_step(true)]}, %{tenant_id: "tenant-1"})
      first = Map.merge(%{id: "first", name: "first", tenant_id: "tenant-1"}, first)
      %Result{message: request} = Runner.run_request(first, @request)

      run(settings(), request)
      assert_received {:called, %{send_traceparent?: true}}
    end

    test "the Configuration step reaches a call in the response phase" do
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      script([{:ok, 200, "ok"}])

      first = Runner.prepare(%{on_receive: [configuration_step(true)]}, %{tenant_id: "tenant-1"})
      first = Map.merge(%{id: "first", name: "first", tenant_id: "tenant-1"}, first)
      %Result{message: request} = Runner.run_request(first, @request)

      Runner.run_response(
        [pipeline(:on_send, settings())],
        %{status: 200, headers: %{}},
        Runner.exchange(request)
      )

      assert_received {:called, %{send_traceparent?: true}}
    end

    test "a step's own off beats the Configuration step" do
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      script([{:ok, 200, "ok"}])

      pipeline = configured_pipeline(true, settings(%{"trace_context" => "off"}))
      Runner.run_request(pipeline, @request)
      assert_received {:called, %{send_traceparent?: false}}
    end

    test "a call made before the Configuration step follows the tenant" do
      Licensing.put_test_override(:features, %{configuration_plugin: true})
      on_exit(fn -> Licensing.delete_test_override(:features) end)
      script([{:ok, 200, "ok"}])

      steps = [
        %{"plugin" => "request", "id" => "call-service", "settings" => settings()},
        configuration_step(true)
      ]

      prepared = Runner.prepare(%{on_receive: steps}, %{tenant_id: "tenant-1"})
      pipeline = Map.merge(%{id: "p", name: "t", tenant_id: "tenant-1"}, prepared)
      Runner.run_request(pipeline, @request)
      assert_received {:called, %{send_traceparent?: false}}
    end

    test "a request without an id (a step played in the editor) gives the call no trace" do
      script([{:ok, 200, "ok"}])
      run(settings(), Map.delete(@request, :id))
      assert_received {:called, %{trace_id: nil, parent_exchange_id: nil}}
    end

    test "a source is the body sent; a value that is not text goes as JSON" do
      script([{:ok, 200, "ok"}])
      request = put_in(@request, [:pipeline_vars, "payload"], %{"texts" => ["a"]})
      run(settings(%{"source" => %{"in" => "vars", "name" => "payload"}}), request)
      assert_received {:called, %{body: ~s({"texts":["a"]}), headers: headers}}
      assert {"content-type", "application/json"} in headers
    end

    test "the call is one level deeper than the exchange" do
      script([{:ok, 200, "ok"}])
      run(settings(), Map.put(@request, :call_depth, 3))
      assert_received {:called, %{depth: 4}}
    end

    test "a status outside success_statuses fails http_status with the status" do
      script([{:ok, 404, "nope"}])
      result = run(settings())

      assert %Result{status: :error, error: %Error{type: "http_status", status: 404}} = result
      refute Map.has_key?(vars(result), "result")
    end

    test "an http_status failure carries the call, the response and its JSON body" do
      script([
        {:ok, 403, ~s({"error":{"code":403,"message":"key not valid"}}),
         [{"Content-Type", "application/json"}, {"X-Trace", "a"}]}
      ])

      assert %Result{status: :error, error: %Error{} = error} =
               run(settings())

      assert error.request == %{
               "method" => "POST",
               "url" => "https://api.example.com:443/v2/translate",
               "query" => %{"lang" => "sv"}
             }

      assert %{
               "status" => 403,
               "headers" => %{"content-type" => "application/json", "x-trace" => "a"},
               "content_type" => "application/json",
               "body" => body,
               "body_truncated" => false,
               "body_binary" => false,
               "exchange_id" => "call-403"
             } = error.response

      # JSON as a variable holds it: decoded, key order kept.
      assert Jason.decode!(Jason.encode!(body)) ==
               %{"error" => %{"code" => 403, "message" => "key not valid"}}

      assert %{"id" => "call-service", "plugin" => "request", "pipeline_id" => "p"} = error.step
    end

    test "a text body stays text, and one over the cap is cut and kept as text" do
      on = settings()
      script([{:ok, 500, "plain failure"}])
      assert %Result{error: %Error{response: %{"body" => "plain failure"}}} = run(on)

      big = ~s({"a":") <> String.duplicate("é", 600_000) <> ~s("})
      script([{:ok, 500, big}])

      assert %Result{error: %Error{response: %{"body" => body, "body_truncated" => true}}} =
               run(on)

      assert is_binary(body) and String.valid?(body)
      assert byte_size(body) <= Error.max_body_bytes(nil)
    end

    test "a body that is not text is left out, and body_binary says there was one" do
      script([{:ok, 500, <<0xFF, 0xFE, 0x00, 0x01>>}])

      assert %Result{error: %Error{response: %{"body" => nil, "body_binary" => true}}} =
               run(settings())

      script([{:ok, 500, ""}])

      assert %Result{error: %Error{response: %{"body_binary" => false}}} = run(settings())
    end

    test "the call's query: a repeated parameter joined, a malformed one kept as sent" do
      script([{:error, "connection", "refused"}])

      settings = settings(%{"url" => "https://api.example.com/v2/x?a=1&a=2&bad=%zz&sp=a+b"})

      assert %Result{error: %Error{type: "connection", request: request}} = run(settings)
      assert request["query"] == %{"a" => "1, 2", "bad" => "%zz", "sp" => "a b"}
    end

    test "a failure without a response carries the call only" do
      script([{:error, "connection", "refused"}])

      assert %Result{error: %Error{type: "connection", status: 502} = error} = run(settings())
      assert error.response == nil

      assert %{"method" => "POST", "url" => "https://api.example.com:443/v2/translate"} =
               error.request
    end

    test "a failed call keeps its type and the status On error reads" do
      for {type, status} <- [
            {"blocked", 403},
            {"connection", 502},
            {"tls", 502},
            {"timeout", 504},
            {"unavailable", 503},
            {"forward_pipeline_failed", 502},
            {"not_found", nil},
            {"depth_exceeded", nil}
          ] do
        script([{:error, type, "it failed"}])

        assert %Result{status: :error, error: %Error{type: ^type, status: ^status}} =
                 run(settings())
      end
    end
  end

  # A response the call read into a file (`Proxy.ForwardCall` spools one
  # over the tenant's threshold) comes back as a `Plugin.Body` handle.
  describe "a spooled response" do
    setup do
      dir = Path.join(System.tmp_dir!(), "request_spool_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    defp spooled(dir, bytes) do
      path = Path.join(dir, "call-#{System.unique_integer([:positive])}-held-call")
      File.write!(path, bytes)
      {:file, path, byte_size(bytes)}
    end

    test "a whole-body target takes the file as the body", %{dir: dir} do
      body = spooled(dir, :binary.copy("r", 100_000))
      script([{:ok, 200, body}])

      result =
        Runner.run_body(
          [pipeline(:on_receive, settings(%{"target" => %{"in" => "request_body"}}))],
          :request_body,
          {:inline, "sent"},
          nil,
          Runner.exchange(@request)
        )

      assert result.status == :cont
      assert result.body == body
    end

    test "a variable target reads it as JSON and removes the file", %{dir: dir} do
      {:file, path, _} =
        body = spooled(dir, ~s({"text":") <> :binary.copy("t", 100_000) <> ~s("}))

      script([{:ok, 200, body}])

      result = run(settings())
      assert result.status == :cont
      assert byte_size(vars(result)["result"]["text"]) == 100_000
      refute File.exists?(path)
    end

    test "a response the step does not take removes its file", %{dir: dir} do
      {:file, path, _} = body = spooled(dir, :binary.copy("n", 100_000))
      script([{:ok, 404, body}])

      assert %Result{status: :error, error: %Error{type: "http_status"}} = run(settings())
      refute File.exists?(path)
    end
  end

  # A source the exchange holds in a file (`Proxy.BodySpool` spools a body
  # over the tenant's threshold) goes to the call as its handle: the step
  # never reads it (`body_handles?/1`), `ForwardCall` sends it from the
  # file, and the file stays the exchange's.
  describe "a source held in a file" do
    setup do
      dir = Path.join(System.tmp_dir!(), "request_source_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    defp held(dir, bytes) do
      path = Path.join(dir, "exchange-#{System.unique_integer([:positive])}-held-request")
      File.write!(path, bytes)
      {:file, path, byte_size(bytes)}
    end

    defp run_held(settings, body, exchange \\ Runner.exchange(@request), opts \\ []) do
      Runner.run_body(
        [pipeline(:on_receive, settings)],
        :request_body,
        body,
        nil,
        exchange,
        opts
      )
    end

    @source %{"source" => %{"in" => "request_body"}}

    # The step reads the file once, streamed, for the call's fingerprint
    # (`fingerprint/1`); the body itself is never read into its memory.
    test "is sent as the handle and left in place", %{dir: dir} do
      {:file, path, _} = body = held(dir, :binary.copy("s", 200_000))
      script([{:ok, 200, "{}"}])

      result = run_held(settings(@source), body)

      assert result.status == :cont
      assert result.body == body
      assert_received {:called, %{body: ^body, headers: headers}}
      refute Enum.any?(headers, fn {name, _} -> String.downcase(name) == "content-type" end)
      assert File.exists?(path)
    end

    # Its source is not its side's body, so it runs on the response head.
    test "a response step sends the request body the exchange kept", %{dir: dir} do
      request_body = held(dir, :binary.copy("k", 200_000))
      script([{:ok, 200, "{}"}])

      Runner.run_response(
        [pipeline(:on_send, settings(@source))],
        %{status: 200, headers: %{}},
        %{Runner.exchange(@request) | request_body: request_body}
      )

      assert_received {:called, %{body: ^request_body}}
    end

    test "a JSON path reads it within the exchange's body limit", %{dir: dir} do
      script([{:ok, 200, "{}"}])
      by_path = %{"source" => %{"in" => "request_body", "path" => "$.id"}}

      run_held(settings(by_path), held(dir, ~s({"id":"o-1"})), Runner.exchange(@request),
        cap: 1_048_576
      )

      assert_received {:called, %{body: "o-1"}}

      huge = {:file, Path.join(dir, "never-opened"), 17 * 1024 * 1024}

      assert %Result{status: :error, error: %Error{type: "invalid_source", message: message}} =
               run_held(settings(by_path), huge, Runner.exchange(@request), cap: 1_048_576)

      assert message =~ "over the exchange's body limit of 1048576 bytes"
    end

    # The read runs in processes of its own under the step heap limit
    # (`StepHeap.max_words/1`): the scan for the body's size, the decode
    # for the value's. One that passes it is killed and the step fails, the
    # proxy's own process untouched. The limit is lowered here, as no body
    # within the exchange's limit reaches the production floor.
    test "a JSON path read that passes its memory limit fails the step", %{dir: dir} do
      before = Application.get_env(:alternera_plugin_sdk, :step_heap)

      Application.put_env(:alternera_plugin_sdk, :step_heap,
        floor_words: 200_000,
        words_per_byte: 0
      )

      on_exit(fn ->
        if before,
          do: Application.put_env(:alternera_plugin_sdk, :step_heap, before),
          else: Application.delete_env(:alternera_plugin_sdk, :step_heap)
      end)

      AlterneraProxy.LogLevelHelpers.raise_module_level(Location, :warning)
      # 1.6 MB: room for the scan, whose 64 KiB file blocks count against
      # it, not for the array's 300,000 decoded elements.
      # An array of small numbers, so the decode builds a heap of terms; a
      # long string would be a sub-binary of the body and never trip it.
      pad = Enum.map_join(1..300_000, ",", fn _ -> "1" end)
      body = held(dir, ~s({"id":"o-1","pad":[) <> pad <> "]}")
      {:ok, location} = Location.parse(%{"in" => "request_body", "path" => "$.pad"})

      view =
        Location.empty_view()
        |> Map.put(:request_body, body)
        |> Map.put(:limits, %{body_bytes: %{request_body: 1_048_576}})

      # Read outside the runner: the runner limits the step's own process
      # with the same StepHeap and would stop the step first.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, message} = Location.read(location, view)
          assert message =~ "stopped at its memory limit"
        end)

      assert log =~ "passed its memory limit"

      # The id beside it is read through the index, the array never decoded.
      {:ok, by_id} = Location.parse(%{"in" => "request_body", "path" => "$.id"})
      assert Location.read(by_id, view) == {:ok, "o-1"}
    end

    # No 16 MiB cap of its own: the limit, the claim and the reader's heap
    # limit bound it.
    test "a JSON path reads a body past 16 MiB when no limit stands in its way", %{dir: dir} do
      script([{:ok, 200, "{}"}])
      by_path = %{"source" => %{"in" => "request_body", "path" => "$.id"}}
      pad = :binary.copy("p", 17 * 1024 * 1024)

      run_held(settings(by_path), held(dir, ~s({"id":"o-2","pad":"#{pad}"})))
      assert_received {:called, %{body: "o-2"}}
    end

    # The claim is for the value the path picks, not for the body: 14 times
    # the 500 KB string here, past the whole 5 MiB, not its 5-byte neighbour.
    test "a JSON path read the proxy has no memory for fails the step", %{dir: dir} do
      before = HeldBytesBudget.set_limit(5 * 1_048_576)
      on_exit(fn -> HeldBytesBudget.set_limit(before) end)
      by_path = %{"source" => %{"in" => "request_body", "path" => "$.pad"}}
      body = held(dir, ~s({"id":"o-3","pad":"#{:binary.copy("p", 500_000)}"}))

      assert %Result{
               status: :error,
               error: %Error{type: "body_too_large", status: 413, message: message}
             } = run_held(settings(by_path), body)

      assert message =~ "the step would hold about 6.7 MiB"
      refute_received {:called, _}
    end

    test "a JSON path read the proxy has no room for now fails as its load, 503", %{dir: dir} do
      before = HeldBytesBudget.set_limit(20 * 1_048_576)
      on_exit(fn -> HeldBytesBudget.set_limit(before) end)
      by_path = %{"source" => %{"in" => "request_body", "path" => "$.pad"}}
      body = held(dir, ~s({"id":"o-4","pad":"#{:binary.copy("p", 500_000)}"}))

      # Another exchange holds most of the budget for longer than the read waits.
      holder =
        Task.async(fn ->
          {:ok, claim} = HeldBytesBudget.claim(15 * 1_048_576)
          receive do: (:release -> HeldBytesBudget.release(claim))
        end)

      Process.sleep(50)

      try do
        assert %Result{
                 status: :error,
                 error: %Error{
                   type: "memory_limit",
                   status: 503,
                   retry_after_ms: retry,
                   message: message
                 }
               } = run_held(settings(by_path), body)

        assert is_integer(retry) and retry > 0
        assert message =~ "budget could not take"
        refute_received {:called, _}
      after
        send(holder.pid, :release)
        Task.await(holder)
      end
    end

    test "each retry sends the same file again", %{dir: dir} do
      body = held(dir, :binary.copy("r", 100_000))
      script([{:ok, 500, "a"}, {:ok, 200, "{}"}])
      retry = %{"retry" => %{"max_attempts" => 2, "delay_ms" => 0, "on" => ["5xx"]}}

      assert run_held(settings(Map.merge(@source, retry)), body).status == :cont
      assert_received {:called, %{body: ^body}}
      assert_received {:called, %{body: ^body}}
    end
  end

  # The most of the response the call reads (`ForwardCall`'s `:cap`): a
  # whole-body target is held as the exchange's body, so the step's
  # pipeline's limit raises it; anything read whole into memory stays at
  # 16 MiB.
  describe "the call's response cap" do
    @default_cap 16 * 1024 * 1024

    # A body target runs in the body phase.
    defp cap_for(%{"in" => "request_body"} = target, identity) do
      script([{:ok, 200, "{}"}])

      Runner.run_body(
        [Map.merge(pipeline(:on_receive, settings(%{"target" => target})), identity)],
        :request_body,
        {:inline, "sent"},
        nil,
        Runner.exchange(@request)
      )

      assert_received {:call_opts, opts}
      Keyword.fetch!(opts, :cap)
    end

    defp cap_for(target, identity) do
      script([{:ok, 200, "{}"}])

      Runner.run_request(
        Map.merge(pipeline(:on_receive, settings(%{"target" => target})), identity),
        @request
      )

      assert_received {:call_opts, opts}
      Keyword.fetch!(opts, :cap)
    end

    test "a whole-body target takes the pipeline's limit, none for 0" do
      body = %{"in" => "request_body"}
      assert cap_for(body, %{body_max_bytes: 0}) == :infinity
      assert cap_for(body, %{body_max_bytes: 64 * 1024 * 1024}) == 64 * 1024 * 1024
    end

    test "a limit below 16 MiB, or none set, leaves 16 MiB" do
      body = %{"in" => "request_body"}
      assert cap_for(body, %{body_max_bytes: 1_048_576}) == @default_cap
      assert cap_for(body, %{}) == @default_cap
    end

    test "a variable or a JSON path stays at 16 MiB whatever the limit" do
      assert cap_for(%{"in" => "vars", "name" => "result"}, %{body_max_bytes: 0}) == @default_cap

      assert cap_for(%{"in" => "request_body", "path" => "$.a"}, %{body_max_bytes: 0}) ==
               @default_cap
    end
  end

  describe "retries and redirects" do
    test "two attempts on 500, then http_status; every attempt is recorded" do
      script([{:ok, 500, "a"}, {:ok, 500, "b"}])

      result =
        run(settings(%{"retry" => %{"max_attempts" => 2, "delay_ms" => 10, "on" => ["5xx"]}}))

      assert %Result{status: :error, error: %Error{type: "http_status", status: 500}} = result
      # Each attempt is a call of its own, in the same trace.
      assert_received {:called, %{trace_id: "exchange-1"}}
      assert_received {:called, %{trace_id: "exchange-1"}}
      refute_received {:called, _}
    end

    test "a listed error is retried; an unlisted one is not" do
      script([{:error, "connection", "refused"}, {:ok, 200, ~s("ok")}])
      retry = %{"max_attempts" => 3, "on" => ["connection"]}
      result = run(settings(%{"retry" => retry}))
      assert result.status == :cont
      assert %{attempts: 2, calls: [%{attempt: 1}, %{attempt: 2}]} = summary(result)

      script([{:error, "tls", "bad certificate"}, {:ok, 200, "ok"}])
      assert %Result{error: %Error{type: "tls"}} = run(settings(%{"retry" => retry}))
    end

    test "the delays count against the step's timeout" do
      script([{:ok, 503, ""}, {:ok, 503, ""}, {:ok, 503, ""}])

      retry = %{"max_attempts" => 3, "delay_ms" => 400, "backoff" => "linear", "on" => ["5xx"]}
      started = System.monotonic_time(:millisecond)

      result =
        Runner.run_request(
          pipeline(:on_receive, settings(%{"retry" => retry}))
          |> put_in([:flow, :request, Access.at(0), :timeout_ms], 500),
          @request
        )

      assert %Result{status: :error, error: %Error{type: "http_status"}} = result
      assert System.monotonic_time(:millisecond) - started < 1_000
    end

    test "an attempt held past attempt_timeout_ms is cut off and the next one goes" do
      # F51: without a time of its own, the held attempt takes all the step's.
      script([{:hold, 5_000}, {:ok, 200, ~s("ok")}])
      retry = %{"max_attempts" => 3, "on" => ["timeout"]}

      assert %Result{error: %Error{type: "timeout"}} = run_within(retry, 600)
      assert_received {:called, _}
      refute_received {:called, _}

      script([{:hold, 5_000}, {:ok, 200, ~s("ok")}])
      started = System.monotonic_time(:millisecond)
      result = run_within(Map.put(retry, "attempt_timeout_ms", 200), 2_000)

      assert result.status == :cont
      assert System.monotonic_time(:millisecond) - started < 1_000

      assert %{attempts: 2, calls: [%{attempt: 1, status: nil}, %{attempt: 2, status: 200}]} =
               summary(result)
    end

    test "attempts all cut off fail as timeout, saying it was the attempt's time" do
      script([{:hold, 5_000}, {:hold, 5_000}])
      retry = %{"max_attempts" => 2, "on" => ["timeout"], "attempt_timeout_ms" => 150}

      assert %Result{
               error: %Error{
                 type: "timeout",
                 status: 504,
                 message: "no complete response within the attempt's 150 ms"
               }
             } = run_within(retry, 2_000)
    end

    test "a turn waited for past the attempt's time keeps its reason" do
      script([:turn_wait])
      retry = %{"max_attempts" => 1, "attempt_timeout_ms" => 150}

      assert %Result{
               error: %Error{
                 type: "timeout",
                 message:
                   "the call's time ran out waiting for its turn, within the attempt's 150 ms"
               }
             } = run_within(retry, 2_000)
    end

    test "the step's timeout still ends an attempt whose own time is longer" do
      script([{:hold, 5_000}])
      retry = %{"max_attempts" => 2, "on" => ["timeout"], "attempt_timeout_ms" => 4_000}

      assert %Result{error: %Error{type: "timeout", message: message}} = run_within(retry, 300)
      refute message =~ "attempt's"
    end

    @tag :capture_log
    test "a Location that does not parse is no redirect, not a crash" do
      script([{:ok, 302, "", [{"Location", "http://["}]}])

      assert %Result{error: %Error{type: "http_status", status: 302}} =
               run(settings(%{"follow_redirects" => true}))
    end

    test "a POST redirected as a GET drops what described its body" do
      script([{:ok, 303, "", [{"Location", "/v2/done"}]}, {:ok, 200, ~s("ok")}])

      run(
        settings(%{
          "follow_redirects" => true,
          "headers" => [%{"name" => "Content-Type", "value" => "text/plain"}]
        })
      )

      assert_received {:called, %{method: "POST", headers: [{"Content-Type", "text/plain"}]}}
      assert_received {:called, %{method: "GET", headers: []}}
    end

    test "a template value is one encoded part of the path or query" do
      script([{:ok, 200, "ok"}])
      request = put_in(@request, [:pipeline_vars, "lang"], "sv&x=1#frag /")
      run(settings(), request)

      assert_received {:called, %{url: url}}
      assert url == "https://api.example.com/v2/translate?lang=sv%26x%3D1%23frag%20/"
    end

    test "a template value cannot climb to another path of the origin" do
      for name <- ["../admin", "a/./b", ".."] do
        assert %Result{error: %Error{type: "invalid_request"}} =
                 run(
                   settings(%{"url" => "https://api.example.com/files/${var.name}"}),
                   put_in(@request, [:pipeline_vars, "name"], name)
                 )
      end

      refute_received {:called, _}

      script([{:ok, 200, "ok"}])

      run(
        settings(%{"url" => "https://api.example.com/files/${var.name}"}),
        put_in(@request, [:pipeline_vars, "name"], "v1.2/..x")
      )

      assert_received {:called, %{url: "https://api.example.com/files/v1.2/..x"}}
    end

    test "a redirect is a status unless follow_redirects, which follows the same origin" do
      location = [{"Location", "/v2/moved"}]
      script([{:ok, 302, "", location}])
      assert %Result{error: %Error{type: "http_status", status: 302}} = run(settings())

      script([{:ok, 302, "", location}, {:ok, 200, ~s("there")}])
      result = run(settings(%{"follow_redirects" => true}))
      assert vars(result)["result"] == "there"
      assert_received {:called, %{method: "POST"}}
      assert_received {:called, %{url: "https://api.example.com/v2/moved", method: "GET"}}

      script([{:ok, 302, "", [{"Location", "https://elsewhere.example/x"}]}])

      assert %Result{error: %Error{type: "http_status", status: 302}} =
               run(settings(%{"follow_redirects" => true}))
    end
  end

  describe "running" do
    test "in a provisional pass it sends nothing and asks for the deciding pass" do
      result = run(settings(), Map.put(@request, :body_match, :assumed))

      assert result.status == :cont
      refute_received {:called, _}
      assert %{needs_body: true} = summary(result)

      applied = Runner.applied(pipeline(:on_receive, settings()), result)
      assert BodyMatch.body_needed?([applied])
    end

    test "a preview says what it would call and sends nothing" do
      result = run(settings(), @request, %{dry_run?: true})

      assert result.status == :cont
      refute_received {:called, _}

      assert %{
               would_call: "POST https://api.example.com/v2/translate?lang=sv",
               as_proxy_user_id: @user
             } = summary(result)
    end

    test "a call past the step's timeout is stopped, not waited for" do
      script([{:sleep, 5_000}])

      prepared =
        pipeline(:on_receive, settings())
        |> put_in([:flow, :request, Access.at(0), :timeout_ms], 200)

      started = System.monotonic_time(:millisecond)

      assert %Result{status: :error, error: %Error{type: "timeout"}} =
               Runner.run_request(prepared, @request)

      assert System.monotonic_time(:millisecond) - started < 1_500
    end

    @tag :capture_log
    test "a crash in the call fails the step crashed" do
      script([:crash])
      assert %Result{status: :error, error: %Error{type: "crashed"}} = run(settings())
    end

    test "an exchange that arrives at the depth cap runs no step" do
      depth = Runner.max_call_depth()
      result = run(settings(), Map.put(@request, :call_depth, depth))

      assert %Result{status: :error, error: %Error{type: "depth_exceeded"}} = result
      refute_received {:called, _}
    end
  end
end
