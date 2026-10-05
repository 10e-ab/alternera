defmodule ReactiveProxy.Proxy.Streaming.BodyRewriteTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Compression
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Proxy.Streaming.BodyRewrite

  @append [%{"type" => "body", "action" => "append", "value" => "!"}]

  # One applied pipeline whose Transform step has these request-side
  # transformations, prepared as the engine hands it over.
  defp pipelines(transformations, execution_data \\ nil) do
    pipeline = %{
      id: Ecto.UUID.generate(),
      steps:
        Runner.prepare([
          %{
            "plugin" => "request_transform",
            "settings" => %{"transformations" => transformations}
          }
        ])
    }

    if execution_data, do: [Map.put(pipeline, :execution_data, execution_data)], else: [pipeline]
  end

  defp rewrite(entity, coding, cap, transformations),
    do: BodyRewrite.rewrite(entity, coding, cap, pipelines(transformations), :request)

  describe "rewrite/5" do
    test "an identity body" do
      assert {:ok, "hi!", "hi!", [[%{outcome: :applied}]]} = rewrite("hi", nil, 100, @append)
      assert {:ok, "hi!", "hi!", _} = rewrite("hi", "identity", 100, @append)
    end

    for coding <- ~w(gzip deflate br zstd) do
      test "a #{coding} body comes back in #{coding}" do
        {:ok, encoded} = Compression.compress("hello", unquote(coding))

        assert {:ok, rewritten, "hello!", _outcomes} =
                 rewrite(encoded, unquote(coding), 100, @append)

        assert Compression.decompress_capped(rewritten, unquote(coding), 100) == {:ok, "hello!"}
      end
    end

    test "a body the transformations leave as it was is reported unchanged" do
      json = [%{"type" => "body", "action" => "json_remove", "field" => "missing"}]
      assert {:unchanged, [[%{outcome: :applied}]]} = rewrite(~s({"a":1}), nil, 100, json)
    end

    test "is skipped for a coding it cannot decode, or several" do
      assert {:skip, _} = rewrite("x", "compress", 100, @append)
      assert {:skip, _} = rewrite("x", "gzip, br", 100, @append)
    end

    test "is skipped over the cap, decoded size included" do
      assert {:skip, "body over the cap"} = rewrite("123456", nil, 5, @append)

      gzipped = :zlib.gzip(String.duplicate("a", 1_000))
      assert {:skip, "body over the cap"} = rewrite(gzipped, "gzip", 100, @append)
    end

    test "is skipped when the transformations would make the body larger than the cap" do
      grow = [%{"type" => "body", "action" => "append", "value" => "123456"}]
      assert {:skip, "rewritten body over the cap"} = rewrite("abc", nil, 5, grow)
    end

    test "is skipped for a truncated stream" do
      gzipped = :zlib.gzip(String.duplicate("abc", 100))
      truncated = binary_part(gzipped, 0, div(byte_size(gzipped), 2))

      assert {:skip, "body cannot be decoded" <> _} =
               rewrite(truncated, "gzip", 10_000, @append)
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

    test "a failed step marks the side failed with its error" do
      outcome =
        {:applied, [[%{plugin: "transform", outcome: :failed, summary: %{}, error: "boom"}]]}

      [pipeline] =
        BodyRewrite.record_outcome(pipelines(@append, %{summary: %{}}), :request, outcome)

      assert pipeline.execution_data.summary.body.request ==
               %{status: "failed", skipped: [], error: "boom"}
    end

    test "leaves a pipeline without execution data alone" do
      [bare] = pipelines(@append)
      assert BodyRewrite.record_outcome([bare], :request, {:skipped, "off"}) == [bare]
    end
  end
end
