defmodule AlterneraProxy.Pipelines.CachePrivateVersionTest do
  @moduledoc """
  A cache container's own entries belong to the version of its pipeline's
  steps (spec 062 R4, Q2): a save that changes the steps leaves the old
  entries unreachable, and the sweeper drops them. Entries in a named
  store are the tenant's and survive.
  """
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Sweeper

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

    versions = tenant.id |> private_refs() |> Enum.map(&elem(&1, 2))
    assert length(versions) == 2
    assert v1 in versions
    v2 = Enum.find(versions, &(&1 != v1))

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
