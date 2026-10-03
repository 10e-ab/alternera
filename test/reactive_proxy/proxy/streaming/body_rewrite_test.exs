defmodule ReactiveProxy.Proxy.Streaming.BodyRewriteTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Compression
  alias ReactiveProxy.Proxy.Streaming.BodyRewrite

  @append [%{"type" => "body", "action" => "append", "value" => "!"}]

  describe "rewrite/4" do
    test "an identity body" do
      assert BodyRewrite.rewrite("hi", nil, 100, @append) == {:ok, "hi!", "hi!", []}
      assert BodyRewrite.rewrite("hi", "identity", 100, @append) == {:ok, "hi!", "hi!", []}
    end

    for coding <- ~w(gzip deflate br zstd) do
      test "a #{coding} body comes back in #{coding}" do
        {:ok, encoded} = Compression.compress("hello", unquote(coding))

        assert {:ok, rewritten, "hello!", []} =
                 BodyRewrite.rewrite(encoded, unquote(coding), 100, @append)

        assert Compression.decompress_capped(rewritten, unquote(coding), 100) == {:ok, "hello!"}
      end
    end

    test "a body the transformations leave as it was is reported unchanged" do
      json = [%{"type" => "body", "action" => "json_remove", "field" => "missing"}]
      assert BodyRewrite.rewrite(~s({"a":1}), nil, 100, json) == {:unchanged, []}
    end

    test "is skipped for a coding it cannot decode, or several" do
      assert {:skip, _} = BodyRewrite.rewrite("x", "compress", 100, @append)
      assert {:skip, _} = BodyRewrite.rewrite("x", "gzip, br", 100, @append)
    end

    test "is skipped over the cap, decoded size included" do
      assert {:skip, "body over the cap"} = BodyRewrite.rewrite("123456", nil, 5, @append)

      gzipped = :zlib.gzip(String.duplicate("a", 1_000))
      assert {:skip, "body over the cap"} = BodyRewrite.rewrite(gzipped, "gzip", 100, @append)
    end

    test "is skipped when the transformations would make the body larger than the cap" do
      grow = [%{"type" => "body", "action" => "append", "value" => "123456"}]
      assert {:skip, "rewritten body over the cap"} = BodyRewrite.rewrite("abc", nil, 5, grow)
    end

    test "is skipped for a truncated stream" do
      gzipped = :zlib.gzip(String.duplicate("abc", 100))
      truncated = binary_part(gzipped, 0, div(byte_size(gzipped), 2))

      assert {:skip, "body cannot be decoded" <> _} =
               BodyRewrite.rewrite(truncated, "gzip", 10_000, @append)
    end
  end

  describe "record_outcome/3" do
    defp rule(transformations, execution_data \\ %{transformations_applied: %{}}) do
      %{request_transformations: transformations, execution_data: execution_data}
    end

    test "notes the outcome on rules with body transformations on that side only" do
      header = [%{"type" => "headers", "add" => %{"x" => "1"}}]

      [with_body, without] =
        BodyRewrite.record_outcome(
          [rule(@append), rule(header)],
          :request,
          {:skipped, "body over the cap"}
        )

      assert with_body.execution_data.transformations_applied.body ==
               %{request: %{status: "skipped", reason: "body over the cap"}}

      assert without.execution_data.transformations_applied == %{}
    end

    test "lists the transformations that were skipped" do
      [rule] =
        BodyRewrite.record_outcome([rule(@append)], :request, {
          :applied,
          [%{action: "json_set", reason: "body is not JSON"}]
        })

      assert rule.execution_data.transformations_applied.body.request == %{
               status: "applied",
               skipped: [%{action: "json_set", reason: "body is not JSON"}]
             }
    end

    test "leaves a rule without execution data alone" do
      bare = %{request_transformations: @append}
      assert BodyRewrite.record_outcome([bare], :request, {:skipped, "off"}) == [bare]
    end
  end
end
