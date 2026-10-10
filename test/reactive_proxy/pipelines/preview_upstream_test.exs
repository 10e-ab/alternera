defmodule ReactiveProxy.Pipelines.PreviewUpstreamTest do
  @moduledoc """
  The upstream call in the preview: the node's state (answered, recorded,
  called), stale against the recorded request and against an earlier call,
  calling it through the sender seam, and the response side running on the
  response of the call.

  async: false — the sender is stubbed through the application env.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.PipelineFactory
  alias ReactiveProxy.Pipelines.Preview
  alias ReactiveProxy.Pipelines.PreviewUpstream
  alias ReactiveProxy.Pipelines.StepOutputs

  defmodule StubSender do
    @moduledoc false
    def replay(attrs, opts) do
      [test | _] = Process.get(:"$callers") || [self()]
      send(test, {:sent, attrs, opts})

      Agent.get_and_update(__MODULE__, fn
        [next | rest] -> {next, rest}
        [] -> {{:ok, %{status: 201, headers: [{"x-fresh", "yes"}], body: ~s({"fresh":true})}}, []}
      end)
    end
  end

  @tenant "00000000-0000-0000-0000-000000000000"

  setup do
    previous = Application.get_env(:reactive_proxy, :upstream_play)
    Application.put_env(:reactive_proxy, :upstream_play, StubSender)

    start_supervised!(%{
      id: StubSender,
      start: {Agent, :start_link, [fn -> [] end, [name: StubSender]]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:reactive_proxy, :upstream_play, previous),
        else: Application.delete_env(:reactive_proxy, :upstream_play)
    end)

    :ok
  end

  defp exchange(attrs \\ %{}) do
    Map.merge(
      %{
        id: "019a0000-0000-7000-8000-000000000001",
        tenant_id: @tenant,
        direction: :forward,
        method: "GET",
        url: "https://api.example.com/orders",
        request_headers: %{"accept" => "application/json", "host" => "api.example.com"},
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true})
      },
      attrs
    )
  end

  defp pipeline(request_rewrites, attrs \\ %{}) do
    Map.merge(
      %{
        id: "p",
        name: "orders",
        tenant_id: @tenant,
        host_pattern: "api.example.com",
        conditions: []
      },
      request_rewrites
      |> then(&PipelineFactory.side_steps("request", &1))
      |> PipelineFactory.sections_from()
    )
    |> Map.merge(attrs)
  end

  defp run(pipeline, exchange, opts \\ []),
    do:
      Preview.run(
        pipeline,
        exchange,
        Keyword.merge([body_transformations_enabled: true, body_cap: 100_000], opts)
      )

  test "an unchanged request runs on the recorded response, not stale" do
    result = run(pipeline([]), exchange())

    assert result.upstream.state == "recorded"
    refute result.upstream.stale?
    assert result.upstream.forwarded == %{method: "GET", url: "https://api.example.com/orders"}
    assert result.upstream.playable?
    assert result.upstream.safe_method?
    assert result.response.before.status == 200
  end

  test "a recorded URL with its scheme's default port is the same URL" do
    result = run(pipeline([]), exchange(%{url: "https://api.example.com:443/orders"}))
    refute result.upstream.stale?, inspect(result.upstream)
    assert PreviewUpstream.canonical_url("http://h:80/x?p=:80") == "http://h/x?p=:80"
    assert PreviewUpstream.canonical_url("http://h:8080/x") == "http://h:8080/x"
  end

  test "a request the steps changed makes the recorded response stale" do
    result = run(pipeline([%{"type" => "headers", "set" => %{"X-Env" => "staging"}}]), exchange())

    assert result.upstream.state == "recorded"
    assert result.upstream.stale?
    assert result.upstream.changed == ["headers"]

    moved =
      run(pipeline([%{"type" => "path", "action" => "prefix", "value" => "/v2"}]), exchange())

    assert moved.upstream.changed == ["URL"]
    assert moved.upstream.call_then.url == "https://api.example.com/orders"
    assert moved.upstream.call_now.url == "https://api.example.com/v2/orders"
  end

  test "an exchange a pipeline already changed compares against what it forwarded" do
    # The recording holds the request as forwarded (X-Env set) and the
    # original; the preview starts from the original and sets it again.
    recorded =
      exchange(%{
        request_headers: %{"accept" => "application/json", "x-env" => "staging"},
        original_request: %{
          "method" => "GET",
          "url" => "https://api.example.com/orders",
          "headers" => %{"accept" => "application/json"}
        }
      })

    result = run(pipeline([%{"type" => "headers", "set" => %{"x-env" => "staging"}}]), recorded)
    refute result.upstream.stale?, inspect(result.upstream)
  end

  test "a step that answers leaves the upstream uncontacted" do
    respond = %{"plugin" => "respond", "settings" => %{"status" => 204, "body" => ""}}
    result = run(pipeline([], %{on_receive: [respond]}), exchange())

    assert result.upstream.state == "answered"
    refute result.upstream.playable?
  end

  test "calling sends the forwarded request once and the response side runs on the answer" do
    result =
      run(pipeline([%{"type" => "headers", "set" => %{"X-Env" => "staging"}}]), exchange(),
        play: PreviewUpstream.key()
      )

    assert_received {:sent, attrs, opts}
    assert attrs.mode == :direct
    assert attrs.url == "https://api.example.com/orders"
    assert {"X-Env", "staging"} in attrs.headers
    assert opts[:timeout] == PreviewUpstream.default_timeout_ms()

    assert result.upstream.state == "called"
    assert result.response.before.status == 201
    assert result.played.step_id == PreviewUpstream.key()
    assert result.played.played.record["response"]["status"] == 201
  end

  test "a failed call keeps the recorded response and says why" do
    Agent.update(StubSender, fn _ -> [{:error, "connection refused"}] end)
    result = run(pipeline([]), exchange(), play: PreviewUpstream.key())

    assert result.upstream.state == "recorded"
    assert result.upstream.play_error == "connection refused"
    assert result.played == nil
    assert result.response.before.status == 200
  end

  test "a reverse-proxy exchange is not called" do
    result = run(pipeline([]), exchange(%{direction: :reverse}), play: PreviewUpstream.key())

    refute_received {:sent, _, _}
    refute result.upstream.playable?
    assert result.upstream.unplayable_reason =~ "reverse-proxy"
  end

  describe "a saved upstream response" do
    defp saved_entry do
      result = run(pipeline([]), exchange(), play: PreviewUpstream.key())
      StepOutputs.entry(result.played.played, %{tenant_id: nil, source: "run"})
    end

    test "later previews run the response side on it, stale once the request changes" do
      entry = saved_entry()
      outputs = %{PreviewUpstream.key() => entry}

      current = run(pipeline([], %{step_outputs: outputs}), exchange())
      assert current.upstream.state == "called"
      refute current.upstream.stale?
      assert current.response.before.status == 201
      assert current.response.before.headers["x-fresh"] == "yes"
      assert current.upstream.saved_output.status == 201

      changed =
        run(
          pipeline([%{"type" => "headers", "set" => %{"X-Env" => "staging"}}], %{
            step_outputs: outputs
          }),
          exchange()
        )

      assert changed.upstream.stale?
      assert changed.upstream.changed == ["headers"]
      assert changed.response.before.status == 201
    end

    test "a kept body that is not valid base64 is reported, not raised" do
      entry = %{
        "record" => %{
          "response" => %{
            "status" => 200,
            "headers" => [],
            "body" => %{"base64" => "%%not base64%%"}
          }
        }
      }

      assert %{status: 200, body: {:error, "the kept response's body could not be read"}} =
               PreviewUpstream.saved_response(entry)
    end

    test "the prune keeps it" do
      assert %{"__upstream__" => _} =
               StepOutputs.prune(%{"__upstream__" => %{}, "gone" => %{}}, [])
    end

    test "masking keeps the node" do
      entry = saved_entry()
      result = run(pipeline([], %{step_outputs: %{PreviewUpstream.key() => entry}}), exchange())
      masked = Preview.mask(result, :unmasked)
      assert masked.upstream.saved_output.record["response"]["status"] == 201
      refute Map.has_key?(masked, :played)
    end
  end

  test "reading methods are called without a confirmation" do
    assert PreviewUpstream.safe_method?("get")
    refute PreviewUpstream.safe_method?("POST")
  end
end
