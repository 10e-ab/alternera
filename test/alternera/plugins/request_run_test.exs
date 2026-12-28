defmodule Alternera.Plugins.RequestRunTest do
  @moduledoc """
  A Request step in the editor's preview: the fingerprint of the call it
  resolves, the one step a preview runs for real (`run_step_id`), the record
  such a call returns, the saved output a dry run writes
  (`Pipelines.SavedStepOutputs`), and a call live traffic recorded replayed.

  async: false — the forward side is stubbed through the application env.
  """
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.SavedStepOutputs
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Location
  alias Alternera.Plugins.Request
  alias Alternera.Plugins.Transform

  defmodule StubCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})

      next =
        Agent.get_and_update(__MODULE__, fn
          [next | rest] -> {next, rest}
          [] -> {{200, ~s({"text":"hej"})}, []}
        end)

      case next do
        # A call the forward side took and failed, as `ForwardCall` says it.
        {:error, type, message, exchange_id} ->
          {:error, type, message, %{exchange_id: exchange_id}}

        {status, body} ->
          {:ok,
           %{
             status: status,
             headers: [{"content-type", "application/json"}, {"x-trace", "t1"}],
             body: body,
             exchange_id: "call-exchange-1"
           }}
      end
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"

  @request %{
    id: "exchange-1",
    method: "GET",
    url: "http://h/orders",
    path: "/orders",
    headers: %{},
    pipeline_vars: %{"lang" => "sv"}
  }

  setup do
    previous = Application.get_env(:alternera, :forward_call)
    Application.put_env(:alternera, :forward_call, StubCall)

    start_supervised!(%{
      id: StubCall,
      start: {Agent, :start_link, [fn -> [] end, [name: StubCall]]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera, :forward_call, previous),
        else: Application.delete_env(:alternera, :forward_call)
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
        "as_client_id" => @user
      },
      overrides
    )
  end

  defp step(id, settings), do: %{"plugin" => "request", "id" => id, "settings" => settings}

  defp run(steps, identity, request \\ @request) do
    pipeline =
      Map.merge(
        %{id: "p", name: "t", tenant_id: "tenant-1"},
        Runner.prepare(%{on_receive: steps}, Map.merge(%{tenant_id: "tenant-1"}, identity))
      )

    Runner.run_request(pipeline, request)
  end

  defp outcome(result, id), do: Enum.find(result.outcomes, &(Map.get(&1, :id) == id))

  # A JSON value as plain maps (`JsonPath.decode/1` keeps key order).
  defp plain(value), do: value |> Jason.encode!() |> Jason.decode!()

  defp var(result, name), do: plain(result.exchange.vars[name])

  describe "the fingerprint" do
    test "the dry run and the real run name the same call alike" do
      dry = run([step("a", settings())], %{dry_run?: true})
      refute_received {:called, _}
      real = run([step("a", settings())], %{})
      assert_received {:called, _}

      fingerprint = outcome(dry, "a").summary.fingerprint
      assert "hmac-sha256:" <> _ = fingerprint
      assert outcome(real, "a").summary.fingerprint == fingerprint
    end

    test "it changes with the URL, a header, the body and the client" do
      base = outcome(run([step("a", settings())], %{dry_run?: true}), "a").summary.fingerprint

      variants = [
        settings(%{"url" => "https://api.example.com/v3/translate?lang=${var.lang}"}),
        settings(%{"headers" => [%{"name" => "Accept", "value" => "text/plain"}]}),
        settings(%{"source" => %{"in" => "vars", "name" => "lang"}}),
        settings(%{"as_client_id" => "0192f0c4-0000-7000-8000-000000000002"}),
        settings(%{"method" => "PUT"})
      ]

      for variant <- variants do
        fingerprint =
          outcome(run([step("a", variant)], %{dry_run?: true}), "a").summary.fingerprint

        assert fingerprint != base, "expected #{inspect(variant)} to change the fingerprint"
      end

      changed_var =
        run(
          [step("a", settings())],
          %{dry_run?: true},
          put_in(@request.pipeline_vars["lang"], "en")
        )

      assert outcome(changed_var, "a").summary.fingerprint != base
    end
  end

  describe "the fingerprint of a body held in a file" do
    setup do
      dir = Path.join(System.tmp_dir!(), "request_fp_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    defp call_with(body),
      do: %{method: "POST", url: "https://h/p", headers: [], body: body, as_client_id: @user}

    test "is the fingerprint of its bytes, read from the file", %{dir: dir} do
      bytes = :binary.copy("f", 200_000) <> "{{secret.KEY}}"
      path = Path.join(dir, "held")
      File.write!(path, bytes)
      file = {:file, path, byte_size(bytes)}

      assert Request.fingerprint(call_with(file)) == Request.fingerprint(call_with(bytes))

      assert Request.fingerprint(call_with({:inline, bytes})) ==
               Request.fingerprint(call_with(bytes))

      other = Path.join(dir, "other")
      File.write!(other, :binary.copy("f", 200_000) <> "{{secret.KEZ}}")

      refute Request.fingerprint(call_with({:file, other, byte_size(bytes)})) ==
               Request.fingerprint(call_with(file))

      empty = Path.join(dir, "empty")
      File.write!(empty, "")

      assert Request.fingerprint(call_with({:file, empty, 0})) ==
               Request.fingerprint(call_with(""))
    end

    test "SavedStepOutputs hashes a handle part as its bytes, and the other parts as before",
         %{dir: dir} do
      path = Path.join(dir, "part")
      File.write!(path, "body bytes")

      assert SavedStepOutputs.fingerprint(["a", {:file, path, 10}, nil]) ==
               SavedStepOutputs.fingerprint(["a", "body bytes", nil])
    end

    # The file holds the client's body as it came: a stamp-like token in it
    # is data, hashed as it is, alike in both runs.
    test "the dry run and the real run name a file source with a stamp-like token alike",
         %{dir: dir} do
      path = Path.join(dir, "stamped")
      File.write!(path, :binary.copy("d", 100_000) <> "{{secret.KEY.not-a-real-token}}")
      file = {:file, path, File.stat!(path).size}
      script([{200, "{}"}])

      fingerprint = fn identity ->
        pipeline =
          Map.merge(
            %{id: "p", name: "t", tenant_id: "tenant-1"},
            Runner.prepare(
              %{on_receive: [step("a", settings(%{"source" => %{"in" => "request_body"}}))]},
              Map.merge(%{tenant_id: "tenant-1"}, identity)
            )
          )

        [pipeline]
        |> Runner.run_body(:request_body, file, nil, Runner.exchange(@request))
        |> Map.fetch!(:outcomes)
        |> List.flatten()
        |> Enum.find(&(Map.get(&1, :id) == "a"))
        |> then(& &1.summary.fingerprint)
      end

      dry = fingerprint.(%{dry_run?: true})
      refute_received {:called, _}
      real = fingerprint.(%{})
      assert_received {:called, %{body: ^file}}

      assert "hmac-sha256:" <> _ = dry
      assert real == dry
    end

    test "a played call records the source cut at 64 KB, with its whole size", %{dir: dir} do
      path = Path.join(dir, "played")
      File.write!(path, :binary.copy("p", 70_000))
      file = {:file, path, 70_000}
      script([{200, "{}"}])

      pipeline =
        Map.merge(
          %{id: "p", name: "t", tenant_id: "tenant-1"},
          Runner.prepare(
            %{on_receive: [step("a", settings(%{"source" => %{"in" => "request_body"}}))]},
            %{tenant_id: "tenant-1", dry_run?: true, run_step_id: "a"}
          )
        )

      result = Runner.run_body([pipeline], :request_body, file, nil, Runner.exchange(@request))
      assert_received {:called, %{body: ^file}}

      played = result.outcomes |> List.flatten() |> Enum.find(&(Map.get(&1, :id) == "a"))
      body = played.summary.played.record["request"]["body"]
      assert body["truncated"]
      assert body["size"] == 70_000
      assert byte_size(body["text"]) == 64 * 1024
    end

    # Computed before the HMAC was fed part by part: a saved output's
    # fingerprint must not change under it.
    test "the other parts hash as they always have" do
      assert SavedStepOutputs.fingerprint(["POST", nil, [{"accept", "a/b"}], "x"]) ==
               "hmac-sha256:5fccfea463ed0469242398cfab9d11876c66c25f4756c97c009cc3829bddd5d7"
    end
  end

  describe "running a step" do
    test "the step being run runs for real, the others stay dry, and its writes reach the next step" do
      steps = [
        step("a", settings()),
        step("b", settings(%{"target" => %{"in" => "vars", "name" => "second"}}))
      ]

      result = run(steps, %{dry_run?: true, run_step_id: "a"})

      assert_received {:called, %{url: "https://api.example.com/v2/translate?lang=sv"}}
      refute_received {:called, _}

      assert var(result, "result") == %{"text" => "hej"}
      refute Map.has_key?(result.exchange.vars, "second")

      played = outcome(result, "a").summary.played
      assert played.plugin == "request"
      assert played.fingerprint == outcome(result, "a").summary.fingerprint
      assert [{%{in: :vars, name: "result"}, value}] = played.writes
      assert plain(value) == %{"text" => "hej"}

      assert %{
               "request" => %{"method" => "POST", "headers" => [["Accept", _]]},
               "response" => %{
                 "status" => 200,
                 "exchange_id" => "call-exchange-1",
                 "body" => %{"text" => ~s({"text":"hej"}), "truncated" => false}
               }
             } = played.record

      assert outcome(result, "b").summary.would_call =~ "POST"
    end

    test "a run step that fails has no saved entry" do
      script([{500, "boom"}])
      result = run([step("a", settings())], %{dry_run?: true, run_step_id: "a"})
      assert outcome(result, "a").outcome == :failed
      refute Map.has_key?(outcome(result, "a").summary, :played)
    end

    test "a large body is cut in the record at 64 KB" do
      big = String.duplicate("x", 70_000)
      script([{200, big}])
      result = run([step("a", settings())], %{dry_run?: true, run_step_id: "a"})
      body = outcome(result, "a").summary.played.record["response"]["body"]
      assert body["truncated"]
      assert byte_size(body["text"]) == 64 * 1024
      assert body["size"] == 70_000
    end
  end

  describe "a saved output" do
    defp saved(overrides \\ %{}) do
      played =
        run([step("a", settings())], %{dry_run?: true, run_step_id: "a"})
        |> outcome("a")
        |> get_in([:summary, :played])

      played
      |> SavedStepOutputs.entry(%{tenant_id: nil, source: "run"})
      |> Map.merge(overrides)
    end

    test "a dry run writes it, so the steps after it see the value" do
      entry = saved()
      flush_calls()

      result = run([step("a", settings())], %{dry_run?: true, step_outputs: %{"a" => entry}})

      refute_received {:called, _}
      assert var(result, "result") == %{"text" => "hej"}

      shown = outcome(result, "a").summary.saved_output
      refute shown.stale?
      assert shown.source == "run"
      assert shown.status == 200
      assert shown.exchange_id == "call-exchange-1"
    end

    test "it is stale once the call resolves otherwise, and is still used" do
      entry = saved()

      result =
        run([step("a", settings(%{"method" => "PUT"}))], %{
          dry_run?: true,
          step_outputs: %{"a" => entry}
        })

      assert outcome(result, "a").summary.saved_output.stale?
      assert var(result, "result") == %{"text" => "hej"}
    end

    test "a stale output says what changed" do
      entry = saved()

      url_changed =
        run([step("a", settings(%{"method" => "PUT"}))], %{
          dry_run?: true,
          step_outputs: %{"a" => entry}
        })

      shown = outcome(url_changed, "a").summary.saved_output
      assert shown.changed == ["method"]

      assert shown.call_then == %{
               method: "POST",
               url: "https://api.example.com/v2/translate?lang=sv"
             }

      assert shown.call_now.method == "PUT"

      header_changed =
        run(
          [step("a", settings(%{"headers" => [%{"name" => "Accept", "value" => "text/plain"}]}))],
          %{dry_run?: true, step_outputs: %{"a" => entry}}
        )

      assert outcome(header_changed, "a").summary.saved_output.changed ==
               ["headers, body or client"]

      current = run([step("a", settings())], %{dry_run?: true, step_outputs: %{"a" => entry}})
      assert outcome(current, "a").summary.saved_output.changed == []
    end

    test "writes that were not kept write nothing" do
      # A saved output now replays from its record when the record's body is
      # whole (FR-073); the saved writes are the fallback for a cut body only,
      # so the record here is cut too.
      entry =
        saved(%{"writes" => nil, "writes_kept" => false, "writes_bytes" => 70_000})
        |> put_in(["record", "response", "body", "truncated"], true)

      result = run([step("a", settings())], %{dry_run?: true, step_outputs: %{"a" => entry}})

      refute Map.has_key?(result.exchange.vars, "result")
      refute outcome(result, "a").summary.saved_output.writes_kept?
    end

    # Decision 2A (spec 056 S2): the replay fills the step's outputs too, so
    # a Script after a Request with no target reads them in a preview.
    test "a dry run fills the step's outputs from it, for the steps after it" do
      entry = saved()
      flush_calls()

      reader = %{
        "plugin" => "script",
        "id" => "read",
        "settings" => %{
          "source" => ~s|return steps.a.body.text .. "/" .. steps.a.status|,
          "target" => %{"in" => "vars", "name" => "read"}
        }
      }

      result =
        run([step("a", settings(%{"targets" => []}) |> Map.delete("target")), reader], %{
          dry_run?: true,
          step_outputs: %{"a" => entry}
        })

      refute_received {:called, _}
      assert var(result, "read") == "hej/200"

      # A record whose body was cut gives no body output, and says so.
      cut = put_in(entry, ["record", "response", "body", "truncated"], true)

      result =
        run([step("a", settings(%{"targets" => []}) |> Map.delete("target")), reader], %{
          dry_run?: true,
          step_outputs: %{"a" => cut}
        })

      assert outcome(result, "a").summary.saved_output.body_output == false
      assert %{outcome: :failed} = outcome(result, "read")
    end

    test "a saved response's repeated header reads as a live one does, joined" do
      entry =
        saved()
        |> update_in(["record", "response", "headers"], fn headers ->
          headers ++ [["Set-Cookie", "a=1"], ["set-cookie", "b=2"], ["broken"]]
        end)

      reader = %{
        "plugin" => "script",
        "id" => "read",
        "settings" => %{
          "source" => ~s|return steps.a.headers["set-cookie"]|,
          "target" => %{"in" => "vars", "name" => "cookies"}
        }
      }

      result =
        run([step("a", settings(%{"targets" => []}) |> Map.delete("target")), reader], %{
          dry_run?: true,
          step_outputs: %{"a" => entry}
        })

      assert var(result, "cookies") == "a=1, b=2"
    end

    test "live traffic ignores saved outputs" do
      entry = saved()
      flush_calls()
      result = run([step("a", settings())], %{step_outputs: %{"a" => entry}})
      assert_received {:called, _}
      refute Map.has_key?(outcome(result, "a").summary, :saved_output)
    end

    test "a value over 64 KB is not kept" do
      big = String.duplicate("y", 70_000)
      script([{200, big}])

      played =
        run([step("a", settings())], %{dry_run?: true, run_step_id: "a"})
        |> outcome("a")
        |> get_in([:summary, :played])

      entry = SavedStepOutputs.entry(played, %{tenant_id: nil})
      refute entry["writes_kept"]
      assert entry["writes"] == nil
      assert entry["writes_bytes"] > 64 * 1024
    end
  end

  describe "replay_recorded/2" do
    test "builds the writes, summary and record from a recorded call" do
      {:ok, opts} = Request.init(Map.put(settings(), "direction", "request"))

      exchange = %{
        id: "rec-1",
        method: "POST",
        url: "https://api.example.com/v2/translate?lang=sv",
        status_code: 201,
        request_headers: %{"accept" => "application/json"},
        response_headers: %{"content-type" => "application/json"},
        request_storage_type: "inline_text",
        request_text_body: "",
        response_storage_type: "inline_text",
        response_text_body: ~s({"text":"recorded"})
      }

      assert {:ok, [{%{in: :vars, name: "result"}, value}], summary, record} =
               Request.replay_recorded(opts, exchange)

      assert plain(value) == %{"text" => "recorded"}

      assert summary.status == 201
      assert [%{exchange_id: "rec-1"}] = summary.calls
      assert record["response"]["exchange_id"] == "rec-1"
      assert record["response"]["headers"] == [["content-type", "application/json"]]
    end

    test "a body that cannot be read is refused" do
      {:ok, opts} = Request.init(Map.put(settings(), "direction", "request"))

      exchange = %{
        id: "rec-2",
        method: "GET",
        url: "https://api.example.com/x",
        status_code: 200,
        response_storage_type: "inline_text",
        response_text_body: "{}",
        response_is_truncated: true
      }

      assert {:error, "the recorded response body" <> _} = Request.replay_recorded(opts, exchange)
    end
  end

  describe "replay_failure/2" do
    defp answered(status, body \\ ~s({"reason":"taken"})) do
      %{
        id: "rec-9",
        method: "POST",
        url: "https://api.example.com/v2/translate?lang=sv",
        status_code: status,
        request_headers: %{},
        response_headers: %{"content-type" => "application/json", "retry-after" => "7"},
        response_storage_type: "inline_text",
        response_text_body: body
      }
    end

    defp opts(overrides \\ %{}) do
      {:ok, opts} = Request.init(settings(Map.put(overrides, "direction", "request")))
      opts
    end

    @retry %{"max_attempts" => 3, "delay_ms" => 5000, "on" => ["5xx"]}

    test "a status the step takes is no failure" do
      assert Request.replay_failure(opts(), answered(201)) == nil

      assert Request.replay_failure(opts(%{"success_statuses" => ["2xx", "409"]}), answered(409)) ==
               nil
    end

    test "a redirect the step would follow is no failure" do
      assert Request.replay_failure(opts(%{"follow_redirects" => true}), answered(302)) == nil
    end

    test "any other status is the live call's http_status failure, the response on it" do
      assert %{type: "http_status", message: "the call answered 409", extra: extra} =
               failure = Request.replay_failure(opts(), answered(409))

      assert extra.status == 409
      assert extra.response["status"] == 409
      assert plain(extra.response["body"]) == %{"reason" => "taken"}
      assert extra.response["headers"]["content-type"] == "application/json"
      assert extra.request["method"] == "POST"
      assert extra.request["url"] == "https://api.example.com:443/v2/translate"
      assert extra.outputs["status"] == 409
      assert {failure.retry?, failure.max_attempts} == {false, 1}
    end

    test "says whether the step's retry covers the status, and its attempts" do
      opts = opts(%{"retry" => @retry})

      assert %{retry?: true, max_attempts: 3} = Request.replay_failure(opts, answered(503))
      assert %{retry?: false, max_attempts: 3} = Request.replay_failure(opts, answered(409))
    end

    test "a retry condition is tried on the recorded answer" do
      reason = %{"path" => "$.reason", "values" => ["taken"]}
      retry = %{"max_attempts" => 2, "on" => ["409"], "when" => reason}

      assert %{retry?: true} = Request.replay_failure(opts(%{"retry" => retry}), answered(409))

      other = put_in(retry, ["when", "values"], ["locked"])
      assert %{retry?: false} = Request.replay_failure(opts(%{"retry" => other}), answered(409))
    end

    test "a recorded body is decoded, whatever coding its headers name" do
      retry = %{
        "on" => ["409"],
        "when" => %{"path" => "$.reason", "values" => ["taken"]}
      }

      recorded = fn coding ->
        answered(409)
        |> put_in([:response_headers, "content-encoding"], coding)
        |> Map.put(:response_body_decompressed, true)
      end

      opts = opts(%{"retry" => retry})
      assert %{retry?: true, extra: extra} = Request.replay_failure(opts, recorded.("gzip"))
      assert extra.response["headers"]["content-encoding"] == "gzip"
      # Live, the step cannot decode this one.
      assert %{retry?: false} = Request.replay_failure(opts, recorded.("br"))
    end

    test "says when the step would renew its token: a 401 to a step that authorizes" do
      assert %{renews?: true} =
               Request.replay_failure(opts(%{"authorize" => true}), answered(401))

      assert %{renews?: false} =
               Request.replay_failure(opts(%{"authorize" => true}), answered(403))

      assert %{renews?: false} = Request.replay_failure(opts(), answered(401))
    end
  end

  describe "the To list" do
    defp rows_settings(rows),
      do: settings() |> Map.delete("target") |> Map.put("targets", rows)

    defp to_var(output, name),
      do: %{"output" => output, "to" => %{"in" => "vars", "name" => name}}

    defp to_var(output, key, name),
      do: %{"output" => output, "key" => key, "to" => %{"in" => "vars", "name" => name}}

    test "writes the status, a header by name in any case, and the body, each where its row says" do
      script([{201, ~s({"text":"hej"})}])

      result =
        run(
          [
            step(
              "a",
              rows_settings([
                to_var("body", "result"),
                to_var("status", "status"),
                to_var("headers", "Content-Type", "type"),
                to_var("headers", "x-missing", "missing")
              ])
            )
          ],
          %{}
        )

      assert result.exchange.vars["status"] == 201
      assert result.exchange.vars["type"] == "application/json"
      assert var(result, "result") == %{"text" => "hej"}
      # A header the response lacks writes nothing.
      refute Map.has_key?(result.exchange.vars, "missing")

      # The summary marks the variables header rows write, for redaction.
      assert outcome(result, "a").summary.header_vars == %{
               "type" => "content-type",
               "missing" => "x-missing"
             }
    end

    test "a row writes into a path inside a variable" do
      script([{201, ~s({"text":"hej"})}])

      to_path = fn output, path ->
        %{"output" => output, "to" => %{"in" => "vars", "name" => "ctx", "path" => path}}
      end

      result =
        run(
          [
            step(
              "a",
              rows_settings([to_path.("status", "upstream.status"), to_path.("body", "answer")])
            )
          ],
          %{}
        )

      assert var(result, "ctx") == %{
               "upstream" => %{"status" => 201},
               "answer" => %{"text" => "hej"}
             }
    end

    test "all the headers go to a variable as an object of lower-case names" do
      script([{200, "{}"}])
      result = run([step("a", rows_settings([to_var("headers", "h")]))], %{})

      assert result.exchange.vars["h"] == %{
               "content-type" => "application/json",
               "x-trace" => "t1"
             }
    end

    test "without a body row the call still runs and only its status is written" do
      script([{204, ""}])
      result = run([step("a", rows_settings([to_var("status", "status")]))], %{})

      assert_received {:called, _}
      assert result.exchange.vars == %{"lang" => "sv", "status" => 204}
    end

    test "a dry run names every row" do
      result =
        run(
          [step("a", rows_settings([to_var("status", "s"), to_var("headers", "etag", "e")]))],
          %{dry_run?: true}
        )

      assert outcome(result, "a").summary.targets == [
               "status → variable s",
               "headers etag → variable e"
             ]
    end

    test "the list is checked: the body to one place, no status in the body phase" do
      init = fn rows, direction ->
        Request.init(rows |> rows_settings() |> Map.put("direction", direction))
      end

      # An empty list is allowed now (spec 056): a step may call for its
      # side effect alone.
      assert {:ok, %{targets: []}} = init.([], "request")

      assert {:error, ["targets: the response body goes to one place"]} =
               init.([to_var("body", "a"), to_var("body", "b")], "request")

      assert {:error,
              [
                "targets: a step that writes the response body runs in the body phase" <>
                  _
              ]} =
               init.(
                 [
                   %{"output" => "body", "to" => %{"in" => "response_body"}},
                   %{"output" => "status", "to" => %{"in" => "response_status"}}
                 ],
                 "response"
               )

      assert {:ok, %{target: nil, targets: [%{output: "status"}]}} =
               init.([to_var("status", "s")], "request")
    end

    test "a status the step does not take writes nothing and puts the selected values on the error" do
      script([{404, "not here"}])

      result =
        run(
          [
            step(
              "a",
              rows_settings([
                to_var("body", "result"),
                to_var("status", "status"),
                to_var("headers", "x-trace", "trace")
              ])
            )
          ],
          %{}
        )

      assert result.status == :error
      assert %{type: "http_status", status: 404} = result.error
      # The body is not selected: it was released with the response.
      assert result.error.outputs == %{"status" => 404, "trace" => "t1"}
      assert result.error.header_vars == %{"trace" => "x-trace"}
      refute Map.has_key?(result.exchange.vars, "status")
    end

    test "replay_recorded/2 writes every row, and needs no readable body without a body row" do
      {:ok, opts} =
        Request.init(
          [to_var("status", "status"), to_var("headers", "content-type", "type")]
          |> rows_settings()
          |> Map.put("direction", "request")
        )

      exchange = %{
        id: "rec-3",
        method: "GET",
        url: "https://api.example.com/x",
        status_code: 304,
        response_headers: %{"Content-Type" => "application/json"},
        response_storage_type: "inline_text",
        response_text_body: "{}",
        response_is_truncated: true
      }

      assert {:ok,
              [
                {%{in: :vars, name: "status"}, 304},
                {%{in: :vars, name: "type"}, "application/json"}
              ], %{status: 304}, _record} = Request.replay_recorded(opts, exchange)
    end
  end

  describe "a body written whole carries the service's Content-Type (F49)" do
    defp body_to(to, direction \\ "answer"),
      do:
        settings()
        |> Map.delete("target")
        |> Map.merge(%{
          "direction" => direction,
          "targets" => [%{"output" => "body", "to" => to}]
        })

    defp recorded(headers),
      do: %{
        id: "rec-4",
        method: "GET",
        url: "https://api.example.com/x",
        status_code: 200,
        response_headers: headers,
        response_storage_type: "inline_text",
        response_text_body: ~s({"a":1})
      }

    test "the whole response body takes the response's Content-Type with it" do
      {:ok, opts} = Request.init(body_to(%{"in" => "response_body"}))

      assert {:ok,
              [
                {%{in: :response_body, path: nil}, ~s({"a":1})},
                {%{in: :response_headers, name: "Content-Type"}, "application/vnd.x+json"}
              ], _summary, _record} =
               Request.replay_recorded(
                 opts,
                 recorded(%{"Content-Type" => "application/vnd.x+json"})
               )
    end

    test "the whole request body takes it to the request's Content-Type" do
      {:ok, opts} = Request.init(body_to(%{"in" => "request_body"}, "request"))

      assert {:ok, [_body, {%{in: :request_headers, name: "Content-Type"}, "text/csv"}], _summary,
              _record} = Request.replay_recorded(opts, recorded(%{"content-type" => "text/csv"}))
    end

    test "a row that writes the Content-Type itself wins, and nothing is carried" do
      settings =
        body_to(%{"in" => "response_body"})
        |> Map.update!("targets", fn rows ->
          rows ++
            [
              %{
                "output" => "headers",
                "key" => "x-real-type",
                "to" => %{"in" => "response_headers", "name" => "content-type"}
              }
            ]
        end)

      {:ok, opts} = Request.init(settings)

      headers = %{"Content-Type" => "application/octet-stream", "X-Real-Type" => "text/csv"}

      assert {:ok,
              [
                {%{in: :response_body}, _body},
                {%{in: :response_headers, name: "content-type"}, "text/csv"}
              ], _summary, _record} = Request.replay_recorded(opts, recorded(headers))

      writes =
        Request
        |> CallAdapter.signature(settings, true, false)
        |> Map.fetch!(:writes)

      refute Enum.any?(writes, &(&1.location == %{in: :response_headers, name: "Content-Type"}))
    end

    test "a service that sends no Content-Type carries none" do
      {:ok, opts} = Request.init(body_to(%{"in" => "response_body"}))

      assert {:ok, [{%{in: :response_body}, _body}], _summary, _record} =
               Request.replay_recorded(opts, recorded(%{}))
    end

    test "a JSON path or a variable takes no type" do
      for to <- [
            %{"in" => "response_body", "path" => "$.price"},
            %{"in" => "vars", "name" => "price"}
          ] do
        {:ok, opts} = Request.init(body_to(to))

        assert {:ok, [{location, _value}], _summary, _record} =
                 Request.replay_recorded(opts, recorded(%{"content-type" => "application/json"}))

        refute Map.get(location, :in) in [:request_headers, :response_headers]
      end
    end

    test "the signature declares the header beside the body, and only then" do
      writes = fn to ->
        Request |> CallAdapter.signature(body_to(to), true, false) |> Map.fetch!(:writes)
      end

      assert Enum.any?(
               writes.(%{"in" => "response_body"}),
               &(&1.at == [] and
                   Location.same?(&1.location, %{in: :response_headers, name: "Content-Type"}))
             )

      refute Enum.any?(
               writes.(%{"in" => "vars", "name" => "price"}),
               &(&1.location.in == :response_headers)
             )
    end

    test "in the response body phase the answer's type is replaced by the service's" do
      script([{200, ~s({"text":"hej"})}])

      pipeline =
        Map.merge(
          %{id: "p", name: "t", tenant_id: "tenant-1"},
          Runner.prepare(
            %{after: [step("a", body_to(%{"in" => "response_body"}, "response"))]},
            %{tenant_id: "tenant-1"}
          )
        )

      result =
        Runner.run_body(
          [pipeline],
          :response_body,
          "plain",
          "text/plain",
          Runner.exchange(@request)
        )

      assert result.body == ~s({"text":"hej"})
      assert result.content_type == "application/json"
    end
  end

  describe "a call that does not come back with a response" do
    test "stays on the failed step, with the exchange the forward side recorded it under" do
      script([
        {:error, "forward_pipeline_failed", "spin: the step was stopped", "call-exchange-9"}
      ])

      result = run([step("a", settings())], %{})

      assert result.status == :error
      assert %{type: "forward_pipeline_failed", status: 502} = result.error

      assert %{outcome: :failed, summary: %{calls: [call], outbound_us: outbound_us}} =
               outcome(result, "a")

      assert %{exchange_id: "call-exchange-9", status: nil, attempt: 1, method: "POST"} = call
      assert outbound_us == call.time_us
      # Recorded on the step, not twice on its error.
      refute Map.has_key?(Error.summary(result.error), :calls)
    end

    test "is given less than the step's time, so it ends before the step is stopped" do
      script([{200, ~s({"text":"hej"})}])

      run([step("a", settings())], %{})

      assert_received {:called, call}
      time_left = Runner.default_timeout_ms()
      assert call.timeout_ms <= time_left - Request.call_reserve_ms(time_left)
      assert Request.call_reserve_ms(10_000) == 500
      assert Request.call_reserve_ms(1_000) == 100
    end
  end

  test "Request reaches outside the proxy" do
    assert Request.side_effect?()
    refute Transform.side_effect?()
  end

  defp flush_calls do
    receive do
      {:called, _} -> flush_calls()
    after
      0 -> :ok
    end
  end
end
