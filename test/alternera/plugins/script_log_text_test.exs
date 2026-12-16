defmodule Alternera.Plugins.Script.LogTextTest do
  use ExUnit.Case, async: true

  alias Alternera.Plugins.Script.LogText

  test "control characters and bytes that are not UTF-8 are escaped" do
    assert LogText.safe("a\nb\r\tc\x01\xff") == "a\\nb\\r\\tc\\x01\\xFF"
  end

  test "a long text is cut at 1024 bytes, its invalid bytes still shown" do
    cut = LogText.safe("\xff" <> String.duplicate("a", 2000))

    assert String.starts_with?(cut, "\\xFFaaa")
    assert String.ends_with?(cut, "a…")
    assert byte_size(cut) == 1024 + 3 + byte_size("…")
  end

  test "a character the cut splits is dropped, not escaped" do
    # 1023 bytes of `a`, then `é` (2 bytes) straddling the cut.
    cut = LogText.safe(String.duplicate("a", 1023) <> "é" <> "tail")

    assert cut == String.duplicate("a", 1023) <> "…"
  end
end
