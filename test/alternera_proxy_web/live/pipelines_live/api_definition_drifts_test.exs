defmodule AlterneraProxyWeb.PipelinesLive.ApiDefinitionDriftsTest do
  @moduledoc """
  What the APIs tab holds of each definition's drift
  (`PipelinesLive.ApiDefinitionDrifts`): a held value is read again only
  when what a report reads has changed, or when it failed.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.ApiDefinitionDrifts, as: Drifts

  @at ~U[2026-11-21 10:00:00.000000Z]
  @definition %{id: "d1", revision: 3, updated_at: @at, reverse_site_id: nil}
  @sited %{id: "d2", revision: 1, updated_at: @at, reverse_site_id: "s1"}
  @sites [%{id: "s1", name: "Shop", hostnames: ["shop.example.com"]}]
  @summary {:ok, %{total: 2, drifting: 1, rows: %{}}}

  defp held(definition, value, sites \\ @sites) do
    drifts = Drifts.new()
    Drifts.put(drifts, definition, sites, value, Drifts.basis(drifts, definition, sites))
  end

  test "nothing held is stale" do
    drifts = Drifts.new()
    assert Drifts.get(drifts, "d1") == nil
    stale = Drifts.stale(drifts, [@definition, @sited], @sites)
    assert [{@definition, _basis}, {@sited, _}] = stale
  end

  test "a held report stays fresh until the definition is saved" do
    drifts = held(@definition, @summary)
    assert Drifts.get(drifts, "d1") == @summary
    assert Drifts.stale(drifts, [@definition], @sites) == []

    # A save that took no revision (its hosts, its name) moves updated_at.
    later = %{@definition | updated_at: DateTime.add(@at, 1)}
    assert [{^later, _basis}] = Drifts.stale(drifts, [later], @sites)
    assert [{_revised, _basis}] = Drifts.stale(drifts, [%{@definition | revision: 4}], @sites)
  end

  test "a pipeline or schema write makes every held report stale; the values stay to show" do
    drifts = @definition |> held(@summary) |> Drifts.expire()
    assert Drifts.get(drifts, "d1") == @summary
    assert [{@definition, _basis}] = Drifts.stale(drifts, [@definition], @sites)
  end

  test "a failed report is never fresh, and the next one replaces it" do
    drifts = held(@definition, :error)
    assert Drifts.get(drifts, "d1") == :error
    refute Drifts.fresh?(drifts, @definition, @sites)

    [{definition, basis}] = Drifts.stale(drifts, [@definition], @sites)
    drifts = Drifts.put(drifts, definition, @sites, @summary, basis)
    assert Drifts.get(drifts, "d1") == @summary
    assert Drifts.fresh?(drifts, @definition, @sites)
  end

  test "a library's is held as any other" do
    assert Drifts.fresh?(held(@definition, :library), @definition, @sites)
  end

  test "a site's hostnames are part of it; a site the list lacks is never fresh" do
    drifts = held(@sited, @summary)
    assert Drifts.fresh?(drifts, @sited, @sites)

    renamed = [%{id: "s1", name: "Shop", hostnames: ["store.example.com"]}]
    refute Drifts.fresh?(drifts, @sited, renamed)

    refute Drifts.fresh?(held(@sited, @summary, []), @sited, [])
  end

  test "a report read on what no longer stands is not taken" do
    drifts = Drifts.new()
    basis = Drifts.basis(drifts, @definition, @sites)
    expired = Drifts.expire(drifts)
    current = Drifts.basis(expired, @definition, @sites)
    newer = Drifts.put(expired, @definition, @sites, :library, current)

    assert Drifts.put(newer, @definition, @sites, @summary, basis) == newer
  end

  test "fail marks what was being read; keep drops the definitions that are gone" do
    drifts = held(@definition, @summary)
    failed = Drifts.fail(drifts, [@definition, @sited], @sites)
    assert Drifts.get(failed, "d1") == @summary
    assert Drifts.get(failed, "d2") == :error

    assert Drifts.keep(failed, ["d2"]).values == %{"d2" => :error}
    assert Drifts.keep(failed, ["d2"]).bases == %{}
  end
end
