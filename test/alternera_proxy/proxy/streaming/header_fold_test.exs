defmodule AlterneraProxy.Proxy.Streaming.HeaderFoldTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.HeaderFold

  test "Cookie folds with a semicolon, in any case" do
    assert HeaderFold.join("cookie", "a=1", "b=2") == "a=1; b=2"
    assert HeaderFold.join("Cookie", "a=1", "b=2") == "a=1; b=2"
    assert HeaderFold.separator(:cookie) == "; "
  end

  test "any other field folds with a comma" do
    assert HeaderFold.join("accept", "text/html", "*/*") == "text/html, */*"
    assert HeaderFold.separator("x-cookie") == ", "
  end
end
