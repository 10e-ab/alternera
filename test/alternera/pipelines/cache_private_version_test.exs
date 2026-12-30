defmodule Alternera.Pipelines.CachePrivateVersionTest do
  @moduledoc """
  A cache container's own entries belong to the version of its pipeline's
  steps (spec 062 R4, Q2): a save that changes the steps leaves the old
  entries unreachable, and the sweeper drops them. Entries in a named
  store are the tenant's and survive.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog
  import Alternera.TestHelpers

  alias Alternera.Pipelines
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Sweeper

  @request %{
    method: "GET",
    host: "api.example.com",
    url: "http://api.example.com/r",
    path: "/r",
    headers: %{}
  }

  defp header(value, id),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-v" => value}}]}
    }

  defp sections(value),
    do: %{
      before: [
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{"key" => "k"},
          "id" => "own",
          "steps" => [header(value, "h1")]
        },
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{"key" => "k", "store" => "rates"},
          "id" => "shared",
          "steps" => [header(value, "h2")]
        }
      ],
      implementation: [%{"id" => "up", "type" => "upstream"}]
    }

  defp loaded(tenant_id, id) do
    Pipelines.Cache.clear(tenant_id, :pipeline_changed)
    tenant_id |> Engine.tenant_pipelines() |> Enum.find(&(&1.id == id))
  end

  defp private_refs(tenant_id) do
    for %{ref: {:private, _, _, _} = ref} <- Store.list_stores(tenant_id),
        Store.stats(tenant_id, ref).entries > 0,
        do: ref
  end

  test "a save leaves the old private entries unreachable; the sweeper drops them" do
    tenant = create_tenant()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{tenant_id: tenant.id, name: "rates", host_pattern: "api.example.com"},
          sections("1")
        ),
        authorize?: false
      )
      |> Ash.create!()

    first = loaded(tenant.id, pipeline.id)
    {_, _} = with_log(fn -> Runner.run_request(first, @request) end)
    assert [{:private, id, v1, "own"}] = private_refs(tenant.id)
    assert id == pipeline.id

    pipeline
    |> Ash.Changeset.for_update(:update, sections("2"), authorize?: false)
    |> Ash.update!()

    second = loaded(tenant.id, pipeline.id)
    {result, _} = with_log(fn -> Runner.run_request(second, @request) end)

    # The private container misses under the new version; the named store hits.
    own = Enum.find(result.outcomes, &(&1[:id] == "own"))
    shared = Enum.find(result.outcomes, &(&1[:id] == "shared"))
    assert own.outcome == :miss
    assert shared.outcome == :hit

    # The old version's entries are not counted here: the application's own
    # sweeper may already have dropped them, on its 10 s pass.
    v2 = second.cache_version
    assert v2 != v1
    assert v2 in (tenant.id |> private_refs() |> Enum.map(&elem(&1, 2)))

    :ok = Sweeper.sweep_versions(tenant.id)
    assert [{:private, _, ^v2, "own"}] = private_refs(tenant.id)
    assert %{keys: [_]} = Store.list_keys(tenant.id, {:named, "rates"})
  end

  test "a deleted pipeline's private entries go" do
    tenant = create_tenant()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{tenant_id: tenant.id, name: "gone", host_pattern: "api.example.com"},
          sections("1")
        ),
        authorize?: false
      )
      |> Ash.create!()

    prepared = loaded(tenant.id, pipeline.id)
    with_log(fn -> Runner.run_request(prepared, @request) end)
    assert [_] = private_refs(tenant.id)

    Ash.destroy!(pipeline, authorize?: false)
    Pipelines.Cache.clear(tenant.id, :pipelines_deleted)

    :ok = Sweeper.sweep_versions(tenant.id)
    assert private_refs(tenant.id) == []
  end
end
