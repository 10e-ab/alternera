defmodule Alternera.Proxy.PoolManagerRetireAllTest do
  # async: false — `retire_all_pools/1` closes the upstream connections of
  # every tenant on the node, those of the tests running beside it included.
  use ExUnit.Case, async: false

  alias Alternera.Proxy.PoolManager

  test "retire_all_pools/1 bumps the generation of the pools dialled without a tenant" do
    before = PoolManager.generation(nil)
    assert :ok = PoolManager.retire_all_pools(:trust_store_changed)
    assert PoolManager.generation(nil) > before
  end
end
