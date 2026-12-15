defmodule Alternera.Landscape.GuessTest do
  @moduledoc "What a host no system claims probably is (plan 072 phase 1)."

  use ExUnit.Case, async: true

  alias Alternera.Landscape.Guess

  @erp %{name: "ERP", endpoints: [%{host_pattern: "api.erp.example"}]}
  @shop %{name: "Shop", endpoints: [%{host_pattern: "*.shop.example.co.uk"}]}

  test "a host on the domain of a system is part of it" do
    assert {:part_of, @erp} = Guess.for_host("files.erp.example", [@erp, @shop])
    assert {:part_of, @shop} = Guess.for_host("pay.shop.example.co.uk", [@erp, @shop])
  end

  test "a host pipelines call is a new system; telemetry is noise; else nothing" do
    assert {:new_system, ["p1"]} = Guess.for_host("pay.example", [@erp], ["p1"])
    assert :noise = Guess.for_host("telemetry.vendor.example", [@erp])
    assert :noise = Guess.for_host("cdn.example", [])
    assert :unknown = Guess.for_host("pay.example", [@erp])
  end

  test "the domain keeps a country's second level" do
    assert Guess.domain("a.b.example.com") == "example.com"
    assert Guess.domain("a.example.co.uk") == "example.co.uk"
  end
end
