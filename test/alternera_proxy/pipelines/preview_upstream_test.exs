defmodule AlterneraProxy.Pipelines.PreviewUpstreamTest do
  @moduledoc """
  The upstream call in the preview: the node's state (answered, recorded,
  called), stale against the recorded request and against an earlier call,
  calling it through the sender seam, and the response side running on the
  response of the call.

  async: false — the sender is stubbed through the application env.
  `DataCase` for a sandbox of its own: the preview reads the tenant's
  variables, and without one that read borrowed whatever shared owner an
  earlier test left, which on CI had exited mid-query.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Pipelines.SavedStepOutputs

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
    previous = Application.get_env(:alternera_proxy, :upstream_play)
    Application.put_env(:alternera_proxy, :upstream_play, StubSender)

    start_supervised!(%{
      id: StubSender,
      start: {Agent, :start_link, [fn -> [] end, [name: StubSender]]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :upstream_play, previous),
        else: Application.delete_env(:alternera_proxy, :upstream_play)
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
      SavedStepOutputs.entry(result.played.played, %{tenant_id: nil, source: "run"})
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
               SavedStepOutputs.prune(%{"__upstream__" => %{}, "gone" => %{}}, [])
    end

    test "masking keeps the node" do
      entry = saved_entry()
      result = run(pipeline([], %{step_outputs: %{PreviewUpstream.key() => entry}}), exchange())
      masked = Preview.mask(result, :unmasked)
      assert masked.upstream.saved_output.record["response"]["status"] == 201
      refute Map.has_key?(masked, :played)
    end
  end

  describe "a called response over 64 KB" do
    setup do
      AlterneraProxy.BodySpoolHelpers.spool_storage()
    end

    @pipeline_id "019a0000-0000-7000-8000-0000000000aa"

    defp large_json(bytes),
      do: ~s({"items":") <> String.duplicate("x", bytes) <> ~s("})

    defp answer_with(body) do
      Agent.update(StubSender, fn _ ->
        [{:ok, %{status: 200, headers: [{"content-type", "application/json"}], body: body}}]
      end)
    end

    defp kept_entry(body) do
      answer_with(body)
      result = run(pipeline([], %{id: @pipeline_id}), exchange(), play: PreviewUpstream.key())

      result.played.played
      |> SavedStepOutputs.entry(%{tenant_id: nil, source: "run"})
      |> PreviewUpstream.keep_body(@tenant, @pipeline_id)
    end

    test "is kept whole in the pipeline's file, and later previews run on all of it" do
      body = large_json(200_000)
      entry = kept_entry(body)
      file = PreviewUpstream.body_file(@tenant, @pipeline_id)

      assert %{"file" => true, "format" => "text", "size" => size, "truncated" => false} =
               entry["record"]["response"]["body"]

      assert size == byte_size(body)
      refute Map.has_key?(entry["record"]["response"]["body"], "text")
      assert File.read!(file) == body

      later =
        run(
          pipeline([], %{id: @pipeline_id, step_outputs: %{PreviewUpstream.key() => entry}}),
          exchange()
        )

      assert later.upstream.state == "called"
      assert later.passed.response == %{body: body, content_type: "application/json"}
      assert later.cut_bodies == %{}
    end

    test "the file is readable by the proxy's user only" do
      _entry = kept_entry(large_json(100_000))
      %File.Stat{mode: mode} = File.stat!(PreviewUpstream.body_file(@tenant, @pipeline_id))
      assert Bitwise.band(mode, 0o777) == 0o600
    end

    test "a later small one stays in the entry and removes the file" do
      _large = kept_entry(large_json(100_000))
      file = PreviewUpstream.body_file(@tenant, @pipeline_id)
      assert File.exists?(file)

      small = kept_entry(~s({"small":true}))
      assert small["record"]["response"]["body"]["text"] == ~s({"small":true})
      refute File.exists?(file)
    end

    test "forgetting it removes the file" do
      _entry = kept_entry(large_json(100_000))
      file = PreviewUpstream.body_file(@tenant, @pipeline_id)
      assert File.exists?(file)

      assert :ok = PreviewUpstream.forget_body(@tenant, @pipeline_id)
      refute File.exists?(file)
    end

    test "a file that no longer matches the entry is reported, not shown" do
      entry = kept_entry(large_json(100_000))
      File.write!(PreviewUpstream.body_file(@tenant, @pipeline_id), "other")

      assert %{body: {:error, message}} =
               PreviewUpstream.saved_response(
                 entry,
                 PreviewUpstream.body_file(@tenant, @pipeline_id)
               )

      assert message =~ "no longer matches"
    end

    test "without the pipeline's file it is reported as unreadable" do
      entry = kept_entry(large_json(100_000))
      assert %{body: {:error, message}} = PreviewUpstream.saved_response(entry)
      assert message =~ "cannot read"
    end

    test "the file is only named for UUID ids" do
      assert PreviewUpstream.body_file(@tenant, "../../etc") == nil
      assert PreviewUpstream.body_file(nil, @pipeline_id) == nil
    end
  end

  describe "a compressed called response" do
    defp answer_coded(coding, body) do
      Agent.update(StubSender, fn _ ->
        [
          {:ok,
           %{
             status: 200,
             headers: [{"content-type", "application/json"}, {"Content-Encoding", coding}],
             body: body
           }}
        ]
      end)
    end

    defp call_and_keep(attrs \\ %{}) do
      result = run(pipeline([], attrs), exchange(), play: PreviewUpstream.key())
      entry = SavedStepOutputs.entry(result.played.played, %{tenant_id: nil, source: "run"})
      {result, entry}
    end

    test "runs the response side on the decoded body and keeps it decoded" do
      json = ~s({"gz":true})
      answer_coded("gzip", :zlib.gzip(json))

      {result, entry} = call_and_keep()
      assert result.passed.response == %{body: json, content_type: "application/json"}
      # The head as the upstream sent it.
      assert result.response.before.headers["Content-Encoding"] == "gzip"

      assert %{"text" => ^json, "decoded_from" => "gzip"} = entry["record"]["response"]["body"]

      later = run(pipeline([], %{step_outputs: %{PreviewUpstream.key() => entry}}), exchange())
      assert later.passed.response == %{body: json, content_type: "application/json"}
    end

    test "a large decoded body goes to the file still naming its coding" do
      AlterneraProxy.BodySpoolHelpers.spool_storage()
      json = ~s({"items":") <> String.duplicate("z", 150_000) <> ~s("})
      answer_coded("gzip", :zlib.gzip(json))
      id = "019a0000-0000-7000-8000-0000000000bb"

      {_result, entry} = call_and_keep(%{id: id})
      kept = PreviewUpstream.keep_body(entry, @tenant, id)

      assert %{"file" => true, "decoded_from" => "gzip", "size" => size} =
               kept["record"]["response"]["body"]

      assert size == byte_size(json)
      file = PreviewUpstream.body_file(@tenant, id)
      assert File.read!(file) == json

      # Named decoded, it is read as it is, not decoded again.
      assert %{body: {:ok, ^json}} = PreviewUpstream.saved_response(kept, file)

      # A file holding the body still coded, with no "decoded_from", is
      # decoded when it is read.
      coded = :zlib.gzip(json)
      File.write!(file, coded)

      legacy =
        update_in(kept, ["record", "response", "body"], fn body ->
          body |> Map.delete("decoded_from") |> Map.put("size", byte_size(coded))
        end)

      assert %{body: {:ok, ^json}} = PreviewUpstream.saved_response(legacy, file)
    end

    test "a coding the proxy does not decode is reported and nothing is kept of it" do
      answer_coded("gzip, br", "whatever")

      {result, entry} = call_and_keep()
      assert %{unavailable: reason} = result.passed.response
      assert reason =~ ~s(content-encoding "gzip, br")

      assert %{"undecoded" => ^reason} = entry["record"]["response"]["body"]
      refute Map.has_key?(entry["record"]["response"]["body"], "text")

      later = run(pipeline([], %{step_outputs: %{PreviewUpstream.key() => entry}}), exchange())
      assert later.passed.response == %{unavailable: reason}
    end

    test "a stream that does not decode is reported" do
      answer_coded("gzip", "not gzip at all")

      {result, _entry} = call_and_keep()
      assert %{unavailable: reason} = result.passed.response
      assert reason =~ "does not decode as gzip"
    end

    # An entry kept before called responses were decoded: the body as the
    # upstream coded it (zlib deflate), with no "decoded_from".
    test "an entry kept still coded is decoded for the body steps" do
      coded =
        "eJxkjr0OgjAUhd/lzpXcFqqF1cHJjb1BvJom0JrSMmh4J5/BJ7MYf+N6fr5zLtA1wYS4J6hkmeVClQw6Z49PjasMVyKXKwZHsuRT2NlgetL9ABVmKDhHxKIQEgulhGIQQ6vd4TBQ0AO1zu7nIIO5dHY2MWGzreEj6Ga38zSaB/rtUkfjU5k/MGij92SDjtaERLw8+iluBqeWyFPF2EB+bLokvobTCvWn+Xb0pEWfrNt1DdMb9wUSKJYLjgvOa55Xhfwhloj/rDKT03QHAAD//wMAkANmug=="

      json = :zlib.uncompress(Base.decode64!(coded))

      entry = %{
        "record" => %{
          "response" => %{
            "status" => 200,
            "headers" => [
              ["content-type", "application/json; charset=utf-8"],
              ["transfer-encoding", "chunked"],
              ["content-encoding", "deflate"]
            ],
            "body" => %{"size" => 214, "base64" => coded, "truncated" => false},
            "exchange_id" => nil
          }
        }
      }

      assert %{body: {:ok, ^json}} = PreviewUpstream.saved_response(entry)

      remove =
        PipelineFactory.side_steps("response", [
          %{"type" => "body", "action" => "json_remove", "field" => "timezone_abbreviation"}
        ])

      result =
        run(
          Map.merge(
            pipeline([]),
            Map.merge(PipelineFactory.sections_from(remove), %{
              step_outputs: %{PreviewUpstream.key() => entry}
            })
          ),
          exchange()
        )

      assert %{before: ^json, after: after_steps} = result.bodies.response
      refute Map.has_key?(Jason.decode!(after_steps), "timezone_abbreviation")
    end

    test "an entry kept still coded that does not decode is reported" do
      entry = %{
        "record" => %{
          "response" => %{
            "status" => 200,
            "headers" => [["content-encoding", "deflate"]],
            "body" => %{"text" => "not deflate at all", "truncated" => false}
          }
        }
      }

      assert %{body: {:error, reason}} = PreviewUpstream.saved_response(entry)
      assert reason =~ "does not decode as deflate"
    end

    test "decoded_body/2 leaves an uncoded body as it is" do
      assert PreviewUpstream.decoded_body([{"content-type", "text/plain"}], "plain") ==
               {:ok, "plain"}

      assert PreviewUpstream.decoded_body([{"content-encoding", "identity"}], "plain") ==
               {:ok, "plain"}
    end
  end

  describe "a body the recording kept only in part" do
    test "is named in cut_bodies with its host, until the upstream is called" do
      cut =
        exchange(%{
          response_is_truncated: true,
          response_text_body: ~s({"items":[1,2)
        })

      result = run(pipeline([]), cut)
      assert result.cut_bodies == %{response: %{host: "api.example.com"}}

      called = run(pipeline([]), cut, play: PreviewUpstream.key())
      assert called.cut_bodies == %{}
    end

    test "a step's input is the called response once there is one" do
      cut = exchange(%{response_is_truncated: true, response_text_body: ~s({"items":[1,2)})
      opts = [body_transformations_enabled: true, body_cap: 100_000]

      assert {:error, reason} = Preview.step_input(pipeline([]), cut, :response, opts)
      assert reason =~ "recorded only in part"

      Agent.update(StubSender, fn _ ->
        [
          {:ok,
           %{
             status: 200,
             headers: [{"content-type", "application/json"}],
             body: ~s({"items":[1,2,3]})
           }}
        ]
      end)

      called = run(pipeline([]), cut, play: PreviewUpstream.key())
      entry = SavedStepOutputs.entry(called.played.played, %{tenant_id: nil, source: "run"})
      kept = pipeline([], %{step_outputs: %{PreviewUpstream.key() => entry}})

      assert Preview.step_input(kept, cut, :response, opts) ==
               {:ok, ~s({"items":[1,2,3]}), "application/json"}
    end

    test "names the request side too" do
      cut =
        exchange(%{
          method: "POST",
          request_is_truncated: true,
          request_text_body: ~s({"a":)
        })

      assert %{request: %{host: "api.example.com"}} = run(pipeline([]), cut).cut_bodies
    end
  end

  test "reading methods are called without a confirmation" do
    assert PreviewUpstream.safe_method?("get")
    refute PreviewUpstream.safe_method?("POST")
  end
end
