defmodule AlterneraProxy.Proxy.Streaming.ExchangeHeadsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.ExchangeHeads

  test "changes/2 finds written and new headers, ignoring name case" do
    before = %{"X-A" => "1", "x-b" => ["2"]}
    after_phase = %{"X-A" => "1", "x-b" => ["3"], "X-New" => "n"}

    assert Enum.sort(ExchangeHeads.changes(before, after_phase)) ==
             [{"X-New", "n"}, {"x-b", "3"}]

    assert ExchangeHeads.changes(before, before) == []
  end

  test "apply/2 keeps the spelling, drops repeats of a written name, appends new ones" do
    headers = [{"Set-Cookie", "a"}, {"Host", "h"}, {"set-cookie", "b"}]

    assert ExchangeHeads.apply(headers, [{"set-cookie", "c"}, {"X-New", "n"}]) ==
             [{"Set-Cookie", "c"}, {"Host", "h"}, {"X-New", "n"}]

    assert ExchangeHeads.apply(headers, []) == headers
  end

  test "apply/3 names an added header in lower case for HTTP/2" do
    assert ExchangeHeads.apply([{"host", "h"}], [{"X-New", "n"}], lowercase_names: true) ==
             [{"host", "h"}, {"x-new", "n"}]
  end
end
