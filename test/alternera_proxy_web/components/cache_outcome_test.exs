defmodule AlterneraProxyWeb.Components.CacheOutcomeTest do
  @moduledoc """
  What a Response cache step and its Close show of their outcome
  (`CacheOutcome.step/3`), and a cache's note (`CacheOutcome.note/2`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Components.CacheOutcome

  test "a Response cache step shows its lookup as a cache does" do
    assert %{outcome: "hit", label: "hit", note: note} =
             CacheOutcome.step("response_cache", "responded", %{
               cache: %{status: "hit", key: "GET /rates", age_s: 12},
               skipped_to: "after/1"
             })

    assert note == "12 s old; key GET /rates"

    assert %{outcome: "miss", note: "cached entries ignored; not stored (dry run)"} =
             CacheOutcome.step("response_cache", "applied", %{
               "cache" => %{"status" => "miss", "ignored" => true, "skipped_write" => "dry_run"}
             })

    assert %{outcome: "bypass", note: "the key did not resolve"} =
             CacheOutcome.step("response_cache", "applied", %{
               cache: %{status: "bypass", reason: "key_unresolved"}
             })
  end

  test "its Close says whether it stored the response" do
    assert %{outcome: "applied", label: "stored", note: "stored the response (miss)"} =
             CacheOutcome.step("close", "applied", %{
               released: "rc",
               cache: %{status: "miss", kept: true}
             })

    assert %{outcome: "bypass", label: "not stored", note: "not stored: store_when did not hold"} =
             CacheOutcome.step("close", "applied", %{
               released: "rc",
               cache: %{status: "bypass", reason: "store_when_false"}
             })

    assert %{label: "not stored", note: "nothing stored: the lookup was bypassed"} =
             CacheOutcome.step("close", "applied", %{cache: %{status: "bypass"}})

    # A preview writes nothing, which is not the response rules refusing it.
    assert %{label: "not stored (preview)", note: "a preview never stores" <> _} =
             CacheOutcome.step("close", "applied", %{
               cache: %{status: "bypass", reason: "dry_run", skipped_write: "dry_run"}
             })
  end

  test "other steps, failures and a guard's Close are left alone" do
    assert CacheOutcome.step("close", "applied", %{released: "turn"}) == nil
    assert CacheOutcome.step("response_cache", "failed", %{cache: %{status: "miss"}}) == nil
    assert CacheOutcome.step("rewrite", "applied", %{cache: %{status: "hit"}}) == nil
    assert CacheOutcome.step("response_cache", "applied", nil) == nil
  end
end
