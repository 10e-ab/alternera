defmodule Alternera.Resource.SampleContractTest do
  use Alternera.Resource.Test.Contract

  resource_package_contract Alternera.Resource.Sample,
    samples: %{Alternera.Resource.Sample.Thing => %{code: "AB"}},
    priv: "test/fixtures/priv/resource_repo",
    snapshots: "test/fixtures/priv/resource_snapshots"
end
