defmodule AlterneraProxy.PluginWasmFramework.MemoryLimitTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.PluginWasmFramework.MemoryLimit

  @mib 1_048_576

  test "the default is Flat 4 MiB" do
    assert MemoryLimit.parse(nil, true) == {:ok, {:flat, 4}}
    assert MemoryLimit.bytes({:flat, 4}, 0) == 4 * @mib
  end

  test "Body × starts at 8, never gives less than the floor nor more than the ceiling" do
    assert MemoryLimit.parse(%{"mode" => "body"}, true) == {:ok, {:body, 8}}
    assert MemoryLimit.parse(%{"mode" => "body"}, true, 12) == {:ok, {:body, 12}}
    assert MemoryLimit.parse(%{"mode" => "body", "factor" => 5}, true, 12) == {:ok, {:body, 5}}
    assert MemoryLimit.bytes({:body, 8}, 0) == 8 * @mib
    assert MemoryLimit.bytes({:body, 8}, 4 * @mib) == 32 * @mib
    assert MemoryLimit.bytes({:body, 8}, 100 * @mib) == MemoryLimit.ceiling_mib() * @mib
  end

  test "a flat limit over the ceiling, a bad mode and stray keys are refused" do
    assert {:error, message} = MemoryLimit.parse(%{"mode" => "flat", "mib" => 10_000}, true)
    assert message =~ "max_memory_mib"
    assert {:error, _} = MemoryLimit.parse(%{"mode" => "heap"}, true)
    assert {:error, _} = MemoryLimit.parse(%{"mode" => "flat", "mb" => 3}, true)
    assert {:error, _} = MemoryLimit.parse(%{"mode" => "body", "factor" => 0}, true)
    assert {:error, message} = MemoryLimit.parse("big", true, 12)
    assert message =~ ~s({"mode": "body", "factor": 12})
  end

  test "words for a failure and the summary" do
    assert MemoryLimit.describe({:body, 8}) == "Body × 8"
    assert MemoryLimit.usage(20 * @mib + 1, 32 * @mib) == "21 of 32 MiB"
    assert MemoryLimit.to_settings({:flat, 16}) == %{"mode" => "flat", "mib" => 16}
  end
end
