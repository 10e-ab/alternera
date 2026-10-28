defmodule AlterneraProxy.Proxy.ResponseBodyLimitTest do
  @moduledoc """
  The bound on a response body that a request made by this node holds in
  memory (INT-11 in `docs/PROXY_SECURITY_REVIEW.md`): a probe, a token
  fetch and a replay read the whole response before anything looks at it,
  and the upstream decides how long it is.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.ResponseBodyLimit
  alias AlterneraProxy.Settings.Defaults

  test "the default is the node's bound for a body held in memory" do
    assert ResponseBodyLimit.max_bytes() == Defaults.max_decompressed_body_bytes()

    assert ResponseBodyLimit.max_bytes() == 33_554_432
  end

  test "chunks are appended in order up to the limit" do
    acc = ResponseBodyLimit.new(%{status: 200}, 10)

    assert {:ok, acc} = ResponseBodyLimit.append(acc, "hello")
    assert {:ok, acc} = ResponseBodyLimit.append(acc, "world")

    assert IO.iodata_to_binary(acc.body) == "helloworld"
    assert acc.status == 200
  end

  test "the chunk that passes the limit is refused" do
    acc = ResponseBodyLimit.new(%{}, 10)
    {:ok, acc} = ResponseBodyLimit.append(acc, "0123456789")

    assert ResponseBodyLimit.append(acc, "x") == {:error, {:body_too_large, 10}}
  end

  test "the refusal reads as a sentence" do
    assert ResponseBodyLimit.format({:body_too_large, 33_554_432}) ==
             "the response body is larger than 32 MiB and was not read further"

    assert ResponseBodyLimit.format({:body_too_large, 10}) ==
             "the response body is larger than 10 bytes and was not read further"
  end
end
