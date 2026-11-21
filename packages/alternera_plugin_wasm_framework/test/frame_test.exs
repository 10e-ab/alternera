defmodule AlterneraProxy.PluginWasmFramework.FrameTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.Frame

  defp field(bytes), do: [<<byte_size(bytes)::little-32>>, bytes]

  defp reply(status, flags, a, b, c, outputs),
    do: IO.iodata_to_binary([status, flags, field(a), field(b), field(c), field(outputs)])

  test "a request frame is the source's length, the source and the env as JSON" do
    {:ok, frame} = Frame.request("return 1", %{"a" => 1})
    assert <<8::little-32, "return 1", json::binary>> = IO.iodata_to_binary(frame)
    assert Jason.decode!(json) == %{"a" => 1}
  end

  test "replies decode by their status" do
    assert {:returned, {:raw, "hi"}, nil, %{}} = Frame.decode_reply(reply(0, 0, "hi", "", "", ""))

    assert {:returned, {:json, [1]}, "application/json", %{}} =
             Frame.decode_reply(reply(0, 3, "[1]", "application/json", "", ""))

    assert {:nothing, %{"a" => 1}} = Frame.decode_reply(reply(1, 0, "", "", "", ~s({"a":1})))
    assert :allocation_refused = Frame.decode_reply(<<4>>)
    assert {:error, _why} = Frame.decode_reply(<<0, 0, 9::little-32, "short">>)
  end

  test "a check answers its problems with their lines" do
    assert :ok = Frame.decode_check("[]")
    assert {:error, [{2, "bad"}]} = Frame.decode_check(~s([{"line":2,"message":"bad"}]))
  end
end
