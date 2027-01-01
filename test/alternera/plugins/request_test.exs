defmodule Alternera.Plugins.RequestTest do
  @moduledoc """
  The Request plugin (FR-040 to FR-057) through the runner, with the
  forward side stubbed (`:forward_call`): its settings, the call it
  builds, the target it writes, the statuses and errors it keeps, its
  retries and redirects, the provisional pass, the preview's dry run, and
  the task the runner stops at the step's time.

  The stub is installed for this test's process tree only
  (`Alternera.ScopedEnv`). What lowers a process-wide memory limit is in
  `Alternera.Plugins.RequestMemoryLimitsTest`.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.BodyMatch
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Runner.Result
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugins.Request
  alias Alternera.Proxy.HeldDiskBudget
  alias Alternera.ScopedEnv

  defmodule StubCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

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
    ScopedEnv.put_test_override(:forward_call, StubCall)
    # Supervised, so the next test's start finds the name free.
    start_supervised!(%{
      id: StubCall,
      start: {Agent, :start_link, [fn -> [] end, [name: StubCall]]}
    })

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
        "as_client_id" => @user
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

  describe "load/1" do
    test "a kept header's template is named by its stored index, after a skipped row" do
      headers = [%{"value" => "lost"}, %{"name" => "X-Path", "value" => "${path}"}]

      assert {:ok, %{headers: [{"X-Path", "${path}", 1}]}, [skipped]} =
               Request.load(settings(%{"headers" => headers}))

      assert skipped =~ "name is required"
    end
  end

  describe "init/1 and the settings schema agree" do
    test "follow_redirects and authorize are booleans in both" do
      schema = Map.new(Request.settings_schema(), &{&1.key, &1})

      for key <- ["follow_redirects", "authorize"] do
        assert schema[key].type == :boolean
        assert {:ok, _opts} = Request.init(settings(%{key => true}))
        assert {:ok, _opts} = Request.init(settings(%{key => false}))

        assert {:error, ["#{key} must be true or false"]} ==
                 Request.init(settings(%{key => "true"}))
      end
    end

    test "the retry field lists every key init/1 takes" do
      %{fields: fields} = Enum.find(Request.settings_schema(), &(&1.key == "retry"))

      assert Enum.map(fields, & &1.key) ==
               ~w(max_attempts delay_ms backoff on when attempt_timeout_ms)

      assert {:error, ["retry.max_attempt is not a setting"]} =
               Request.init(settings(%{"retry" => %{"max_attempt" => 3}}))
    end

    test "an unknown direction or setting is refused, not ignored" do
      assert {:error, ["direction must be request, response or answer"]} =
               Request.init(settings(%{"direction" => "sideways"}))

      assert {:error, ["folow_redirects is not a setting"]} =
               Request.init(settings(%{"folow_redirects" => true}))

      for direction <- [nil, "request", "response", "answer"] do
        assert {:ok, _opts} = Request.init(settings(%{"direction" => direction}))
      end
    end
  end

  describe "init/1" do
    test "the URL's origin is fixed; the path and query may hold templates" do
      assert {:ok, opts} = Request.init(Map.put(settings(), "direction", "request"))
      assert opts.origin == "https://api.example.com"
      assert opts.path == "/v2/translate?lang=${var.lang}"
      refute opts.follow_redirects
      assert opts.success_statuses == [200..299]

      assert {:error, ["the url's scheme, host and port take no ${…}" <> _]} =
               Request.init(settings(%{"url" => "https://${var.host}/x"}))

      # A secret may not pick the host: it would send the value to a host
      # its text chose (046 FR-016). A plain variable may, so an
      # environment can name its own service.
      assert {:error, ["the url's scheme, host and port take no ${…}" <> _]} =
               Request.init(settings(%{"url" => "https://{{secret.TOKEN}}.example.com/x"}))

      for url <- ["https://{{API_HOST}}/x", "https://api.example.com:{{PORT}}/x"] do
        assert {:ok, %{origin: origin}} = Request.init(settings(%{"url" => url}))
        assert url == origin <> "/x"
      end

      assert {:error, ["url must be an http:// or https:// URL" <> _]} =
               Request.init(settings(%{"url" => "ftp://h/x"}))

      assert {:error, ["the url carries user:password@" <> _]} =
               Request.init(settings(%{"url" => "https://u:p@api.example.com/x"}))

      assert Request.origin("http://h:8080/a?b=${var.c}") == "http://h:8080"
      assert Request.origin("http://h${var.p}/a") == nil
    end

    test "it refuses framing headers and a missing user, and takes a missing target" do
      assert {:error, ["headers 1: Host is the proxy's to set"]} =
               Request.init(settings(%{"headers" => [%{"name" => "Host", "value" => "x"}]}))

      assert {:error, ["as_client_id is required"]} =
               Request.init(Map.delete(settings(), "as_client_id"))

      # A step without a target is allowed now (spec 056): its targets may
      # be empty, the call made for its side effect alone.
      assert {:ok, %{target: nil, targets: []}} = Request.init(Map.delete(settings(), "target"))
    end

    test "success statuses and the retry group are bounded" do
      assert {:ok, %{success_statuses: [200..204, 304..304, 400..499]}} =
               Request.init(settings(%{"success_statuses" => ["200-204", "304", "4xx"]}))

      assert {:error, ["success status \"2xxx\"" <> _]} =
               Request.init(settings(%{"success_statuses" => ["2xxx"]}))

      # A status may be a number, as stored steps hold them.
      assert {:ok, %{success_statuses: [201..201, 200..299]}} =
               Request.init(settings(%{"success_statuses" => [201, "2xx"]}))

      assert {:error, ["success_statuses is a non-empty list"]} =
               Request.init(settings(%{"success_statuses" => "2xx"}))

      # A stored empty list is no success at all, not the default.
      for empty <- [[], nil] do
        assert {:error, ["success_statuses is a non-empty list"]} =
                 Request.init(settings(%{"success_statuses" => empty}))
      end

      assert {:error, ["retry.max_attempts must be a whole number from 1 to 5"]} =
               Request.init(settings(%{"retry" => %{"max_attempts" => 9}}))

      assert {:error, ["on 1: retry on lists outcomes of" <> _]} =
               Request.init(settings(%{"retry" => %{"on" => ["sometimes"]}}))

      assert {:ok, %{retry: %{attempt_timeout_ms: nil}}} = Request.init(settings())

      assert {:ok, %{retry: %{attempt_timeout_ms: 2_000}}} =
               Request.init(settings(%{"retry" => %{"attempt_timeout_ms" => 2_000}}))

      # A string of digits is its number.
      assert {:ok, %{retry: %{attempt_timeout_ms: 2_000}}} =
               Request.init(settings(%{"retry" => %{"attempt_timeout_ms" => "2000"}}))

      for bad <- [0, 600_001, "2s", 1.5] do
        assert {:error, ["retry.attempt_timeout_ms must be a whole number from 1 to 600000"]} =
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
      assert call.as_client_id == @user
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
        client_id: "caller-1",
        display_name: "Orders app",
        api_key_id: "key-1",
        groups: ["partners"]
      }

      run(settings(), Map.put(@request, :auth_info, caller))
      assert_received {:called, call}

      assert call.on_behalf_of == %{
               method: :api_key,
               client_id: "caller-1",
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
      script([{:ok, 200, "ok"}])

      Runner.run_request(configured_pipeline(true, settings()), @request)
      assert_received {:called, %{send_traceparent?: true}}
    end

    test "the Configuration step reaches the pipelines after it" do
      script([{:ok, 200, "ok"}])

      first = Runner.prepare(%{on_receive: [configuration_step(true)]}, %{tenant_id: "tenant-1"})
      first = Map.merge(%{id: "first", name: "first", tenant_id: "tenant-1"}, first)
      %Result{message: request} = Runner.run_request(first, @request)

      run(settings(), request)
      assert_received {:called, %{send_traceparent?: true}}
    end

    test "the Configuration step reaches a call in the response phase" do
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
      script([{:ok, 200, "ok"}])

      pipeline = configured_pipeline(true, settings(%{"trace_context" => "off"}))
      Runner.run_request(pipeline, @request)
      assert_received {:called, %{send_traceparent?: false}}
    end

    test "a call made before the Configuration step follows the tenant" do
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

    test "a whole-body target takes the pipeline's limit, the instance's ceiling for 0" do
      body = %{"in" => "request_body"}

      assert cap_for(body, %{body_max_bytes: 0}) ==
               HeldDiskBudget.body_max_bytes()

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

  # What a service answers that refuses a record: one status for every
  # refusal, the reason only as text inside the body.
  defp refusal(code) do
    ~s({"error":{"code":"DATABASE_ERROR","details":[{"code":20112,"message":"SVC-20112: Line.#{code}: refused"}]}})
  end

  defp code_retry(on, more \\ %{}) do
    condition =
      Map.merge(
        %{
          "path" => "$.error.details.0.message",
          "operator" => "contains",
          "values" => ["EXIST2", "LOCKED2"]
        },
        more
      )

    settings(%{"retry" => %{"max_attempts" => 2, "on" => on, "when" => condition}})
  end

  defp calls(result), do: Enum.map(summary(result).calls, &{&1.attempt, &1.status})

  describe "the retry setting" do
    test "on takes statuses and ranges beside the outcomes it took" do
      assert {:ok, %{retry: retry}} =
               Request.init(
                 settings(%{"retry" => %{"on" => ["4xx", 409, "500-504", "connection"]}})
               )

      assert retry.on == ["4xx", "409", "500-504", "connection"]
      assert retry.statuses == [400..499, 409..409, 500..504]
      assert retry.condition == nil

      for bad <- ["40x", "600", 99, "504-500", %{}, "sometimes"] do
        assert {:error, ["on 1: retry on lists outcomes of" <> _]} =
                 Request.init(settings(%{"retry" => %{"on" => [bad]}}))
      end
    end

    test "a condition is refused by what is wrong with it" do
      refused = fn condition, on ->
        {:error, [message]} =
          Request.init(settings(%{"retry" => %{"on" => on, "when" => condition}}))

        message
      end

      good = %{"path" => "$.code", "values" => ["A", 20_112]}

      assert {:ok, %{retry: %{condition: %{operator: "equals", values: ["A", "20112"]}}}} =
               Request.init(settings(%{"retry" => %{"when" => good}}))

      assert refused.(good, ["connection", "timeout"]) =~ "retry.on needs a status"
      assert refused.(%{good | "path" => "$"}, ["4xx"]) =~ "retry.when.path"
      assert refused.(%{good | "path" => ""}, ["4xx"]) =~ "path"
      assert refused.(Map.delete(good, "path"), ["4xx"]) =~ "path is required"
      assert refused.(Map.delete(good, "values"), ["4xx"]) =~ "values is required"
      assert refused.(good, "4xx") =~ "retry.on must be a list"
      assert refused.(%{good | "path" => "$.a[0].b"}, ["4xx"]) =~ "$.a.0.b"
      assert refused.(%{good | "values" => ["A\nB"]}, ["4xx"]) =~ "line break"
      assert refused.(%{good | "values" => Enum.to_list(1..21)}, ["4xx"]) =~ "1 to 20 texts"
      assert refused.(%{good | "values" => "A"}, ["4xx"]) =~ "retry.when.values"
      assert refused.(%{good | "values" => []}, ["4xx"]) =~ "values"
      assert refused.(%{good | "values" => ["A", " "]}, ["4xx"]) =~ "none of them empty"
      assert refused.(%{good | "values" => [%{}]}, ["4xx"]) =~ "retry.when.values"
      assert refused.(Map.put(good, "operator", "like"), ["4xx"]) =~ "operator"
      assert refused.(Map.put(good, "vlaues", []), ["4xx"]) =~ "vlaues is not a setting"

      assert refused.(%{"path" => "$.a", "operator" => "regex", "values" => ["(a"]}, ["4xx"]) =~
               "is not a regular expression"
    end
  end

  describe "load/1 of a stored retry" do
    test "skips an outcome it cannot read" do
      load = fn on -> Request.load(settings(%{"retry" => %{"max_attempts" => 2, "on" => on}})) end

      assert {:ok, %{retry: %{on: ["5xx"], max_attempts: 2}}, [_skipped]} = load.(["5xx", nil])
      assert {:ok, %{retry: %{on: ["5xx", "409"]}}, []} = load.(["5xx", 409])
    end
  end

  describe "a retry on chosen answers" do
    test "a listed status is retried, its neighbours are not" do
      retry = settings(%{"retry" => %{"max_attempts" => 2, "on" => ["409", "500-502"]}})

      for {status, attempts} <- [{409, 2}, {500, 2}, {502, 2}, {408, 1}, {503, 1}] do
        script([{:ok, status, ""}, {:ok, status, ""}])
        assert length(calls(run(retry))) == attempts
      end
    end

    test "once on 409 with either code, and the answer after it is the step's" do
      for code <- ["EXIST2", "LOCKED2"] do
        script([{:ok, 409, refusal(code)}, {:ok, 200, ~s({"id":7})}])
        result = run(code_retry(["409"]))

        assert result.status == :cont
        assert calls(result) == [{1, 409}, {2, 200}]
        assert vars(result)["result"]["id"] == 7
      end
    end

    test "not on 409 with another code, nor on another status with a listed one" do
      for {status, code} <- [{409, "NOT_ALLOWED"}, {400, "EXIST2"}, {422, "LOCKED2"}] do
        script([{:ok, status, refusal(code)}])
        result = run(code_retry(["409"]))

        assert %Result{status: :error, error: %Error{type: "http_status", status: ^status}} =
                 result

        assert calls(result) == [{1, status}]
        # The failure carries the answer as without a condition.
        assert result.error.response["body"]["error"]["code"] == "DATABASE_ERROR"
      end
    end

    test "the code is enough whatever the class of the status" do
      for {on, status} <- [{["4xx"], 422}, {["4xx", "5xx"], 500}, {["400-599"], 409}] do
        script([{:ok, status, refusal("LOCKED2")}, {:ok, 200, "{}"}])
        assert calls(run(code_retry(on))) == [{1, status}, {2, 200}]

        script([{:ok, status, refusal("OTHER")}])
        assert calls(run(code_retry(on))) == [{1, status}]
      end
    end

    test "the step before the retried one is called once" do
      script([
        {:ok, 201, ~s({"id":7})},
        {:ok, 409, refusal("EXIST2")},
        {:ok, 200, ~s({"id":7,"updated":true})}
      ])

      create = %{
        "plugin" => "request",
        "id" => "create",
        "settings" =>
          settings(%{
            "url" => "https://api.example.com/lines",
            "target" => %{"in" => "vars", "name" => "created"}
          })
      }

      update = %{
        "plugin" => "request",
        "id" => "update",
        "settings" =>
          Map.merge(code_retry(["409"]), %{
            "method" => "PATCH",
            "url" => "https://api.example.com/lines/${var.created.id}"
          })
      }

      prepared = Runner.prepare(%{on_receive: [create, update]}, %{tenant_id: "tenant-1"})

      result =
        Runner.run_request(
          Map.merge(%{id: "p", name: "t", tenant_id: "tenant-1"}, prepared),
          @request
        )

      assert result.status == :cont
      assert_received {:called, %{method: "POST"}}
      assert_received {:called, %{method: "PATCH"}}
      assert_received {:called, %{method: "PATCH"}}
      refute_received {:called, _}
    end

    test "equals, contains and regex compare the value as text" do
      for {operator, value, body, attempts} <- [
            {"equals", "LOCKED", ~s({"c":"LOCKED"}), 2},
            {"equals", "LOCKED", ~s({"c":"LOCKED2"}), 1},
            {"equals", "LOCKED", ~s({"c":"locked"}), 1},
            {"equals", 20_112, ~s({"c":20112}), 2},
            {"equals", "true", ~s({"c":true}), 2},
            {"contains", "CK", ~s({"c":"LOCKED"}), 2},
            {"regex", "^LOCK(ED|ING)$", ~s({"c":"LOCKING"}), 2},
            {"regex", "^LOCK$", ~s({"c":"LOCKING"}), 1},
            {"contains", "A", ~s({"c":["A"]}), 1},
            {"contains", "null", ~s({"c":null}), 1},
            {"contains", "A", ~s({"d":"A"}), 1}
          ] do
        script([{:ok, 409, body}, {:ok, 409, body}])
        condition = %{"path" => "$.c", "operator" => operator, "values" => [value]}
        assert {body, length(calls(run(code_retry(["409"], condition))))} == {body, attempts}
      end
    end

    test "a coded answer is read decoded, and stays as it came on the error" do
      coded = :zlib.gzip(refusal("EXIST2"))

      script([
        {:ok, 409, coded, [{"content-encoding", "gzip"}]},
        {:ok, 409, coded, [{"content-encoding", "gzip"}]}
      ])

      result = run(code_retry(["409"]))
      assert calls(result) == [{1, 409}, {2, 409}]
      assert result.error.response["body_binary"]
    end

    test "a body the condition cannot be tried on is not retried, and logged without it" do
      # The test config turns logging off; only this module's is turned on.
      Logger.put_module_level(Request.Retry, :warning)
      on_exit(fn -> Logger.delete_module_level(Request.Retry) end)

      long = ~s({"error":{"details":[{"message":"EXIST2 ) <> String.duplicate("x", 1_100_000)

      slow = %{"path" => "$.c", "operator" => "regex", "values" => ["(a+)+$"]}
      slow_body = ~s({"c":"#{String.duplicate("a", 40)}!"})

      for {body, headers, more, reason} <- [
            {"EXIST2 in plain text", [], %{}, "not JSON"},
            {"", [], %{}, "not JSON"},
            {long, [], %{}, "too large"},
            {"EXIST2", [{"content-encoding", "br"}], %{}, "cannot decode"},
            {slow_body, [], slow, "pattern failed"},
            {~s({"c":"#{String.duplicate("a", 5_000)}"}), [], slow, "too long for a pattern"}
          ] do
        script([{:ok, 409, body, headers}, {:ok, 200, "{}"}])

        log =
          capture_log([level: :warning], fn ->
            result = run(code_retry(["409"], more))
            assert %Result{status: :error, error: %Error{status: 409}} = result
            assert calls(result) == [{1, 409}]
          end)

        assert log =~ reason
        refute log =~ "EXIST2"
      end
    end

    test "a connection error goes by on alone, whatever the condition" do
      script([{:error, "connection", "refused"}, {:ok, 200, "{}"}])
      assert run(code_retry(["409", "connection"])).status == :cont

      script([{:error, "timeout", "late"}])
      assert %Result{error: %Error{type: "timeout"}} = run(code_retry(["409", "connection"]))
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

      # The first delay fits with room for a late wake-up; the second, twice as
      # long, is more than what is left and is not waited for.
      retry = %{"max_attempts" => 3, "delay_ms" => 350, "backoff" => "linear", "on" => ["5xx"]}
      started = System.monotonic_time(:millisecond)

      result =
        Runner.run_request(
          pipeline(:on_receive, settings(%{"retry" => retry}))
          |> put_in([:flow, :request, Access.at(0), :timeout_ms], 1_000),
          @request
        )

      assert %Result{status: :error, error: %Error{type: "http_status"}} = result
      assert_received {:called, _}
      assert_received {:called, _}
      refute_received {:called, _}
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

    # F10: a path value was one decoded segment (`..%2Fadmin` on the wire
    # reads `../admin`); it goes out with its `/` encoded, which a service
    # that decodes before it resolves reads as a climb all the same.
    test "a path value cannot climb to another path of the origin either" do
      for name <- ["../admin", "a/../../b", "..", "./x"] do
        assert %Result{error: %Error{type: "invalid_request"}} =
                 run(
                   settings(%{"url" => "https://api.example.com/files/${path.name}"}),
                   Map.put(@request, :path_params, %{"name" => name})
                 ),
               name
      end

      refute_received {:called, _}

      script([{:ok, 200, "ok"}])

      run(
        settings(%{"url" => "https://api.example.com/files/${path.name}"}),
        Map.put(@request, :path_params, %{"name" => "a/b..c"})
      )

      assert_received {:called, %{url: "https://api.example.com/files/a%2Fb..c"}}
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
               as_client_id: @user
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
