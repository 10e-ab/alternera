defmodule AlterneraProxy.Resource.SampleContractTest do
  use AlterneraProxy.Resource.Test.Contract

  resource_package_contract AlterneraProxy.Resource.Sample,
    samples: %{AlterneraProxy.Resource.Sample.Thing => %{code: "AB"}},
    priv: "test/fixtures/priv/resource_repo",
    snapshots: "test/fixtures/priv/resource_snapshots"
end
