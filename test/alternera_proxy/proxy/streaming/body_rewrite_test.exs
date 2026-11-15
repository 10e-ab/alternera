defmodule AlterneraProxy.Proxy.Streaming.BodyRewriteTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Compression
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite

  @append [%{"action" => "append", "value" => "!"}]

  # One applied pipeline whose Transform step has these request-side
  # transformations, prepared as the engine hands it over.
  defp pipelines(transformations, execution_data \\ nil) do
    pipeline =
      Map.merge(
        %{id: Ecto.UUID.generate()},
        Runner.prepare(%{
          on_receive: [%{"plugin" => "transform", "settings" => %{"actions" => transformations}}]
        })
      )

    if execution_data, do: [Map.put(pipeline, :execution_data, execution_data)], else: [pipeline]
  end

  # One applied pipeline whose Transform step runs on the response body.
  defp response_pipelines(transformations) do
    [
      Map.merge(
        %{id: Ecto.UUID.generate()},
        Runner.prepare(%{
          on_send: [
            %{
              "plugin" => "transform",
              "settings" => %{"direction" => "response", "actions" => transformations}
            }
          ]
        })
      )
    ]
  end

  # Execution data as the engine builds it after the request phase: one
  # `summary.steps` entry per node, keyed by its path (format 2).
  defp execution_data(step_count) do
    %{
      success: true,
      error_message: nil,
      summary: %{
        steps:
          for index <- 0..(step_count - 1)//1 do
            %{
              path: "on_receive/#{index}",
              section: :on_receive,
              plugin: "transform",
              outcome: :applied,
              summary: %{}
            }
          end
      }
    }
  end

  defp rewrite(entity, coding, cap, transformations),
    do: BodyRewrite.rewrite(entity, coding, cap, pipelines(transformations), :request)

  # The same pipeline with Over the limit Bypass: a body it cannot hold
  # skips its steps instead of failing them (`BodyRewrite.unheld/5`).
  defp bypass_rewrite(entity, coding, cap, transformations),
    do: BodyRewrite.rewrite(entity, coding, cap, bypassing(pipelines(transformations)), :request)

  defp bypassing(pipelines), do: Enum.map(pipelines, &Map.put(&1, :over_limit, "bypass"))

  describe "rewrite/6" do
    test "an identity body" do
      assert {:ok, "hi!", "hi!", [[%{outcome: :applied}]], nil} = rewrite("hi", nil, 100, @append)
      assert {:ok, "hi!", "hi!", _, nil} = rewrite("hi", "identity", 100, @append)
    end

    for coding <- ~w(gzip deflate br zstd) do
      test "a #{coding} body comes back in #{coding}" do
        {:ok, encoded} = Compression.compress("hello", unquote(coding))

        assert {:ok, rewritten, "hello!", _outcomes, nil} =
                 rewrite(encoded, unquote(coding), 100, @append)

        assert Compression.decompress_capped(rewritten, unquote(coding), 100) == {:ok, "hello!"}
      end
    end

    test "a content type a step sets comes back, with the body it left" do
      script = fn source ->
        [
          Map.merge(
            %{id: "p"},
            Runner.prepare(%{
              on_receive: [%{"plugin" => "script", "settings" => %{"source" => source}}]
            })
          )
        ]
      end

      assert {:ok, "HI", "HI", _outcomes, "text/csv"} =
               BodyRewrite.rewrite(
                 "hi",
                 nil,
                 100,
                 script.(~s|return string.upper(req.body), "text/csv"|),
                 :request,
                 "text/plain"
               )

      # Only the content type changed: the entity goes as it came, still
      # encoded.
      gzipped = :zlib.gzip("hi")

      assert {:ok, ^gzipped, "hi", _outcomes, "text/csv"} =
               BodyRewrite.rewrite(
                 gzipped,
                 "gzip",
                 100,
                 script.(~s|return req.body, "text/csv"|),
                 :request,
                 "text/plain"
               )

      # The same content type again is no change.
      assert {:unchanged, _outcomes} =
               BodyRewrite.rewrite(
                 "hi",
                 nil,
                 100,
                 script.(~s|return req.body, "text/plain"|),
                 :request,
                 "text/plain"
               )
    end

    test "a body the transformations leave as it was is reported unchanged" do
      json = [%{"action" => "json_remove", "field" => "missing"}]
      assert {:unchanged, [[%{outcome: :applied}]]} = rewrite(~s({"a":1}), nil, 100, json)
    end

    test "with Bypass, is skipped for a coding it cannot decode, or several" do
      assert {:skip, _} = bypass_rewrite("x", "compress", 100, @append)
      assert {:skip, _} = bypass_rewrite("x", "gzip, br", 100, @append)
    end

    test "with Refuse, a coding it cannot decode fails the body step body_unavailable" do
      assert {:unchanged, [[%{outcome: :failed, error_type: "body_unavailable", error: message}]]} =
               rewrite("x", "compress", 100, @append)

      assert message =~ ~s(content-encoding "compress" cannot be decoded)
    end

    test "with Bypass, is skipped over the cap, decoded size included" do
      assert {:skip, "body over the cap"} = bypass_rewrite("123456", nil, 5, @append)

      gzipped = :zlib.gzip(String.duplicate("a", 1_000))
      assert {:skip, "body over the cap"} = bypass_rewrite(gzipped, "gzip", 100, @append)
    end

    test "with Refuse, a body over the tenant's cap fails body_too_large naming the cap" do
      for {entity, coding} <- [
            {"123456", nil},
            {:zlib.gzip(String.duplicate("a", 1_000)), "gzip"}
          ] do
        hold = %{cap: 5, over_limit: :bypass, source: :tenant}

        {:unchanged, [[%{outcome: :failed, error_type: "body_too_large"}]], exchange} =
          BodyRewrite.rewrite(
            entity,
            coding,
            hold,
            pipelines(@append),
            :request,
            nil,
            Runner.exchange(nil)
          )

        assert %{status: :error, error: error} = Runner.stop(exchange)
        assert error.status == 413
        assert error.message =~ "over the tenant's body inspection cap of 5 bytes"
      end
    end

    test "with Bypass, keeps the original body, and the step outcomes as skipped, when the result is over the cap" do
      grow = [%{"action" => "append", "value" => "123456"}]

      assert {:unchanged, [[%{outcome: :skipped, summary: %{reason: reason}}]]} =
               bypass_rewrite("abc", nil, 5, grow)

      assert reason == "rewritten body over the cap"
    end

    test "with Refuse, a step that leaves a body over the cap fails body_too_large" do
      grow = [%{"action" => "append", "value" => "123456"}]

      assert {:unchanged, [[%{outcome: :failed, error_type: "body_too_large"}]]} =
               rewrite("abc", nil, 5, grow)
    end

    test "with a pipeline's hold, the reasons name the limit" do
      hold = %{cap: 5, over_limit: :bypass, source: {:pipeline, "large"}}
      assert {:skip, "body over the limit"} = bypass_rewrite("123456", nil, hold, @append)

      grow = [%{"action" => "append", "value" => "123456"}]

      assert {:unchanged, [[%{outcome: :skipped, summary: %{reason: reason}}]]} =
               bypass_rewrite("abc", nil, hold, grow)

      assert reason == "rewritten body over the limit"
    end

    test "with the tenant's hold, the reasons name the cap as before" do
      hold = %{cap: 5, over_limit: :bypass, source: :tenant}
      assert {:skip, "body over the cap"} = bypass_rewrite("123456", nil, hold, @append)
    end

    # A deflate response as an upstream sent it: zlib-wrapped (RFC 1950),
    # its last block after a sync flush, then the Adler-32.
    @deflate_json Base.decode64!(
                    "eJxkjr0OgjAUhd/lzpXcFqqF1cHJjb1BvJom0JrSMmh4J5/BJ7MYf+N6fr5zLtA1wYS4J6hkmeVClQw6Z49PjasMVyKXKwZHsuRT2NlgetL9ABVmKDhHxKIQEgulhGIQQ6vd4TBQ0AO1zu7nIIO5dHY2MWGzreEj6Ga38zSaB/rtUkfjU5k/MGij92SDjtaERLw8+iluBqeWyFPF2EB+bLokvobTCvWn+Xb0pEWfrNt1DdMb9wUSKJYLjgvOa55Xhfwhloj/rDKT03QHAAD//wMAkANmug=="
                  )

    @remove_abbreviation [%{"action" => "json_remove", "field" => "timezone_abbreviation"}]

    defp raw_deflate(data) do
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      raw = IO.iodata_to_binary(:zlib.deflate(z, data, :finish))
      :zlib.close(z)
      raw
    end

    test "a JSON step sees a zlib deflate response decoded, and it goes back as deflate" do
      assert {:ok, rewritten, decoded, [[%{outcome: :applied}]], nil} =
               BodyRewrite.rewrite(
                 @deflate_json,
                 "deflate",
                 10_000,
                 response_pipelines(@remove_abbreviation),
                 :response
               )

      refute Map.has_key?(Jason.decode!(decoded), "timezone_abbreviation")
      assert %{"timezone" => "GMT"} = Jason.decode!(decoded)
      assert :zlib.uncompress(rewritten) == decoded
    end

    test "a JSON step sees a raw deflate response decoded, and it goes back as deflate" do
      json = :zlib.uncompress(@deflate_json)

      assert {:ok, rewritten, decoded, [[%{outcome: :applied}]], nil} =
               BodyRewrite.rewrite(
                 raw_deflate(json),
                 "deflate",
                 10_000,
                 response_pipelines(@remove_abbreviation),
                 :response
               )

      refute Map.has_key?(Jason.decode!(decoded), "timezone_abbreviation")
      assert Compression.decompress_capped(rewritten, "deflate", 10_000) == {:ok, decoded}
    end

    test "a deflate body that does not decode fails body_unavailable with the reason" do
      assert {:unchanged, [[%{outcome: :failed, error_type: "body_unavailable", error: message}]]} =
               BodyRewrite.rewrite(
                 "not deflate at all",
                 "deflate",
                 10_000,
                 response_pipelines(@remove_abbreviation),
                 :response
               )

      assert message =~ "body cannot be decoded"
    end

    test "with Bypass, is skipped for a truncated stream" do
      gzipped = :zlib.gzip(String.duplicate("abc", 100))
      truncated = binary_part(gzipped, 0, div(byte_size(gzipped), 2))

      assert {:skip, "body cannot be decoded" <> _} =
               bypass_rewrite(truncated, "gzip", 10_000, @append)
    end
  end

  # A held body as a `Plugin.Body` handle: the result comes back in the
  # same form, and a file the steps left as it was is never read here.
  describe "rewrite/6 with a body handle" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "body_rewrite_handle_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    defp file_body(dir, bytes) do
      path = Path.join(dir, "held-#{System.unique_integer([:positive])}")
      File.write!(path, bytes)
      {:file, path, byte_size(bytes)}
    end

    test "an inline handle comes back as handles" do
      assert {:ok, {:inline, "hi!"}, {:inline, "hi!"}, _outcomes, nil} =
               rewrite({:inline, "hi"}, nil, 100, @append)
    end

    test "a file body a step changed comes back inline, encoded and decoded", %{dir: dir} do
      large = :binary.copy("a", 70_000)

      assert {:ok, {:inline, encoded}, {:inline, decoded}, _outcomes, nil} =
               rewrite(file_body(dir, large), nil, 100_000, @append)

      assert encoded == large <> "!"
      assert decoded == large <> "!"
    end

    test "a file body the steps left as it was is unchanged", %{dir: dir} do
      json = [%{"action" => "json_remove", "field" => "missing"}]
      body = file_body(dir, ~s({"a":1}))
      assert {:unchanged, [[%{outcome: :applied}]]} = rewrite(body, nil, 100, json)
    end

    test "a file body over the cap is skipped by its size", %{dir: dir} do
      assert {:skip, "body over the cap"} =
               bypass_rewrite(file_body(dir, "123456"), nil, 5, @append)
    end

    test "a compressed file body is decoded within the cap", %{dir: dir} do
      gzipped = :zlib.gzip(String.duplicate("a", 1_000))

      assert {:skip, "body over the cap"} =
               bypass_rewrite(file_body(dir, gzipped), "gzip", 100, @append)

      assert {:ok, {:inline, rewritten}, {:inline, decoded}, _, nil} =
               rewrite(file_body(dir, :zlib.gzip("hello")), "gzip", 100, @append)

      assert decoded == "hello!"
      assert :zlib.gunzip(rewritten) == "hello!"
    end

    test "a result over the cap keeps the original", %{dir: dir} do
      grow = [%{"action" => "append", "value" => "123456"}]

      assert {:unchanged, [[%{outcome: :skipped}]]} =
               bypass_rewrite(file_body(dir, "abc"), nil, 5, grow)
    end
  end

  describe "pipelines_for/2" do
    test "keeps the pipelines with a step asking for that side" do
      header = [%{"type" => "headers", "add" => %{"x" => "1"}}]
      [with_body] = pipelines(@append)
      [without] = pipelines(header)

      assert BodyRewrite.pipelines_for([with_body, without], :request) == [with_body]
      assert BodyRewrite.pipelines_for([with_body, without], :response) == []
    end

    test "keeps the pipelines before the last that asks, for their On error" do
      header = [%{"type" => "headers", "add" => %{"x" => "1"}}]
      [first] = pipelines(header)
      [asking] = pipelines(@append)
      [after_it] = pipelines(header)

      assert BodyRewrite.pipelines_for([first, asking, after_it], :request) == [first, asking]
      assert BodyRewrite.pipelines_for([first, after_it], :request) == []
    end
  end

  describe "stream_or_hold/5" do
    test "an uncoded body whose steps all stream streams" do
      assert {:stream, %{filters: [_], outcomes: [[%{outcome: :streamed}]]}} =
               BodyRewrite.stream_or_hold(pipelines(@append), :request, nil, "text/plain", nil)

      for coding <- ["identity", "", " Identity "] do
        assert {:stream, _plan} =
                 BodyRewrite.stream_or_hold(pipelines(@append), :request, coding, nil, nil)
      end
    end

    test "a coded body holds: there is no streaming encoder" do
      assert {:hold, "the body is coded (gzip)"} =
               BodyRewrite.stream_or_hold(pipelines(@append), :request, "gzip", nil, nil)
    end

    test "a hold that refuses over a pipeline's limit holds" do
      hold = %{cap: 10, over_limit: :refuse, source: {:pipeline, "p"}}

      assert {:hold, "a pipeline refuses bodies over its limit"} =
               BodyRewrite.stream_or_hold(pipelines(@append), :request, nil, nil, nil, hold: hold)

      assert {:stream, _plan} =
               BodyRewrite.stream_or_hold(pipelines(@append), :request, nil, nil, nil,
                 hold: %{hold | over_limit: :bypass}
               )
    end

    test "a hold at the ceiling streams: the ceiling bounds only what is held" do
      hold = %{cap: 1_073_741_824, over_limit: :refuse, source: {:pipeline, "p"}, ceiling?: true}

      assert {:stream, %{outcomes: [[%{outcome: :streamed}]]}} =
               BodyRewrite.stream_or_hold(pipelines(@append), :request, nil, nil, nil, hold: hold)

      assert {:hold, "the body is coded (gzip)"} =
               BodyRewrite.stream_or_hold(pipelines(@append), :request, "gzip", nil, nil,
                 hold: hold
               )
    end

    test "a cascade with one pipeline at 0 streams, whatever the others' limits" do
      [unlimited] = pipelines(@append)
      [limited] = pipelines(@append)
      unlimited = Map.merge(unlimited, %{name: "unlimited", body_max_bytes: 0})

      limited =
        Map.merge(limited, %{name: "limited", body_max_bytes: 4_194_304, over_limit: "refuse"})

      hold = BodyRewrite.hold_cap([unlimited, limited], :request, 1024)
      assert %{over_limit: :refuse, ceiling?: true} = hold

      assert {:stream, _plan} =
               BodyRewrite.stream_or_hold([unlimited, limited], :request, nil, nil, nil,
                 hold: hold
               )
    end

    test "a step that does not stream holds, with its reason" do
      regex = [%{"action" => "regex_replace", "pattern" => "a", "replacement" => "b"}]

      assert {:hold, reason} =
               BodyRewrite.stream_or_hold(pipelines(regex), :request, nil, nil, nil)

      assert reason =~ "regex_replace needs the whole body"
    end
  end

  describe "record_outcome/3" do
    test "notes the outcome on pipelines with a body step on that side only" do
      header = [%{"type" => "headers", "add" => %{"x" => "1"}}]

      [with_body, without] =
        BodyRewrite.record_outcome(
          pipelines(@append, %{summary: %{}}) ++ pipelines(header, %{summary: %{}}),
          :request,
          {:skipped, "body over the cap"}
        )

      assert with_body.execution_data.summary.body ==
               %{request: %{status: "skipped", reason: "body over the cap"}}

      assert without.execution_data.summary == %{}
    end

    test "lists the transformations that were skipped" do
      skipped = [%{action: "json_set", reason: "body is not JSON"}]

      outcome =
        {:applied,
         [[%{plugin: "transform", outcome: :applied, summary: %{skipped: skipped}, error: nil}]]}

      [pipeline] =
        BodyRewrite.record_outcome(pipelines(@append, %{summary: %{}}), :request, outcome)

      assert pipeline.execution_data.summary.body.request == %{
               status: "applied",
               skipped: skipped
             }
    end

    test "a streamed side is recorded streamed, each step with its outcome" do
      outcome =
        {:streamed,
         [
           [
             %{
               plugin: "transform",
               path: "on_receive/0",
               section: :on_receive,
               outcome: :streamed,
               summary: %{bytes_in: 3},
               error: nil
             }
           ]
         ]}

      [pipeline] =
        BodyRewrite.record_outcome(pipelines(@append, execution_data(1)), :request, outcome)

      assert pipeline.execution_data.summary.body.request == %{status: "streamed", skipped: []}

      assert [%{request_body: %{outcome: :streamed, summary: %{bytes_in: 3}}}] =
               pipeline.execution_data.summary.steps
    end

    test "a failed step marks the side failed with its error" do
      outcome =
        {:applied, [[%{plugin: "transform", outcome: :failed, summary: %{}, error: "boom"}]]}

      [pipeline] =
        BodyRewrite.record_outcome(pipelines(@append, %{summary: %{}}), :request, outcome)

      assert pipeline.execution_data.summary.body.request ==
               %{status: "failed", skipped: [], error: "boom"}
    end

    test "with Bypass, a result over the cap is recorded as skipped, with each step's outcome" do
      grow = [%{"action" => "append", "value" => "123456"}]
      pipelines = bypassing(pipelines(grow, execution_data(1)))
      {:unchanged, outcomes} = BodyRewrite.rewrite("abc", nil, 5, pipelines, :request)

      [pipeline] = BodyRewrite.record_outcome(pipelines, :request, {:unchanged, outcomes})
      data = pipeline.execution_data

      assert data.summary.body.request.status == "skipped"
      assert data.summary.body.request.reason == "rewritten body over the cap"

      assert [%{request_body: %{outcome: :skipped, summary: %{reason: _}}}] = data.summary.steps
      assert data.success
    end

    test "with Bypass, a result over a pipeline's limit is recorded as skipped with the limit's reason" do
      grow = [%{"action" => "append", "value" => "123456"}]
      pipelines = bypassing(pipelines(grow, execution_data(1)))
      hold = %{cap: 5, over_limit: :bypass, source: {:pipeline, "large"}}
      {:unchanged, outcomes} = BodyRewrite.rewrite("abc", nil, hold, pipelines, :request)

      [pipeline] = BodyRewrite.record_outcome(pipelines, :request, {:unchanged, outcomes})

      assert pipeline.execution_data.summary.body.request ==
               %{status: "skipped", reason: "rewritten body over the limit"}
    end

    test "records each body step's outcome in summary.steps, like the head phases" do
      outcome =
        {:applied,
         [
           [
             %{
               path: "on_receive/0",
               plugin: "transform",
               outcome: :applied,
               summary: %{n: 1},
               error: nil
             }
           ]
         ]}

      [pipeline] =
        BodyRewrite.record_outcome(pipelines(@append, execution_data(1)), :request, outcome)

      assert [%{plugin: "transform", outcome: :applied, request_body: entry}] =
               pipeline.execution_data.summary.steps

      assert entry == %{outcome: :applied, summary: %{n: 1}}
    end

    test "a failed body step marks the execution failed with its error" do
      outcome =
        {:applied,
         [
           [
             %{
               path: "on_receive/0",
               plugin: "transform",
               outcome: :failed,
               summary: %{},
               error: "boom"
             }
           ]
         ]}

      [pipeline] =
        BodyRewrite.record_outcome(pipelines(@append, execution_data(1)), :request, outcome)

      data = pipeline.execution_data
      refute data.success
      assert data.error_message =~ "transform"
      assert data.error_message =~ "boom"
      assert [%{request_body: %{outcome: :failed, error: "boom"}}] = data.summary.steps
    end

    test "leaves a pipeline without execution data alone" do
      [bare] = pipelines(@append)
      assert BodyRewrite.record_outcome([bare], :request, {:skipped, "off"}) == [bare]
    end
  end

  describe "put_content_type/2" do
    test "replaces the header in place, its name's case kept, later ones dropped" do
      headers = [{"X-A", "1"}, {"Content-TYPE", "a/b"}, {"X-B", "2"}, {"content-type", "c/d"}]

      assert BodyRewrite.put_content_type(headers, "text/csv") ==
               [{"X-A", "1"}, {"Content-TYPE", "text/csv"}, {"X-B", "2"}]
    end

    test "adds one when there is none, in the list's case convention" do
      assert BodyRewrite.put_content_type([{":status", "200"}, {"x-a", "1"}], "text/csv") ==
               [{":status", "200"}, {"x-a", "1"}, {"content-type", "text/csv"}]

      assert BodyRewrite.put_content_type([{"X-A", "1"}], "text/csv") ==
               [{"X-A", "1"}, {"Content-Type", "text/csv"}]
    end

    test "nil leaves the headers" do
      assert BodyRewrite.put_content_type([{"Content-Type", "a/b"}], nil) ==
               [{"Content-Type", "a/b"}]
    end
  end

  # The exchange's `pipeline_time` counts a held body's phase whole, so the
  # phase charges what it cost to the exchange it hands back.
  describe "rewrite/7 charges the phase to the exchange" do
    test "a rewritten request body charges the request body phase" do
      assert {:ok, "hi!", "hi!", _outcomes, nil, exchange} =
               BodyRewrite.rewrite(
                 "hi",
                 nil,
                 100,
                 pipelines(@append),
                 :request,
                 nil,
                 Runner.exchange(nil)
               )

      assert %{request_body: us, response: nil, response_body: nil} = exchange.phase_us
      assert is_integer(us) and us >= 0
    end

    test "an unchanged response body charges the response body phase, added to what was there" do
      exchange = Runner.charge_phase(Runner.exchange(nil), :response_body, 1_000_000)
      json = [%{"action" => "json_remove", "field" => "missing"}]

      assert {:unchanged, _outcomes, exchange} =
               BodyRewrite.rewrite(
                 ~s({"a":1}),
                 nil,
                 100,
                 pipelines(json),
                 :response,
                 nil,
                 exchange
               )

      assert exchange.phase_us.response_body >= 1_000_000
      assert exchange.phase_us.request_body == nil
    end

    test "a skipped body charges nothing: no exchange comes back" do
      assert {:skip, _reason} =
               BodyRewrite.rewrite(
                 "x",
                 "compress",
                 100,
                 bypassing(pipelines(@append)),
                 :request,
                 nil,
                 Runner.exchange(nil)
               )
    end
  end
end
