defmodule Alternera.TenantFeaturesTest do
  @moduledoc """
  A tenant's feature switches (`Alternera.TenantFeatures`): who may write
  them, that they reach the settings cache at once, and which page belongs
  to which feature.
  """
  use Alternera.DataCase, async: true

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import ExUnit.CaptureLog
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant
  alias Alternera.Pipelines.{EnvironmentReleases, Releases}
  alias Alternera.SettingsCache
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Environment
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  test "everything but the simulator is on for a new tenant", %{tenant: tenant} do
    assert tenant.features_off == TenantFeatures.off_by_default()

    for %{id: id} <- TenantFeatures.all(),
        do: assert(TenantFeatures.off?(tenant.id, id) == (id == :simulator))

    assert TenantFeatures.off?(nil, :simulator)
    refute TenantFeatures.off?(nil, :pipelines)
  end

  test "a switch reaches the settings cache and is announced", %{tenant: tenant, admin: admin} do
    TenantFeatures.subscribe()
    id = tenant.id

    assert {:ok, %{features_off: ["simulator", "specs"]}} =
             TenantFeatures.put(tenant, :specs, false, admin)

    assert TenantFeatures.off?(id, :specs)
    assert_receive {:tenant_features_changed, ^id, :specs, false}

    # The caller's copy is old: the other feature's switch is kept.
    assert {:ok, %{features_off: ["alerts", "simulator", "specs"]}} =
             TenantFeatures.put(tenant, :alerts, false, admin)

    assert {:ok, %{features_off: ["alerts", "simulator"]}} =
             TenantFeatures.put(tenant, :specs, true, admin)

    refute TenantFeatures.off?(id, :specs)
  end

  test "another tenant's switches are its own", %{tenant: tenant, admin: admin} do
    other = create_tenant()
    {:ok, _} = TenantFeatures.put(tenant, :pipelines, false, admin)
    refute TenantFeatures.off?(other.id, :pipelines)
  end

  test "only an admin of the tenant switches", %{tenant: tenant} do
    for role <- ["developer", "log_viewer"] do
      member = create_user()
      create_membership(member, tenant, role)
      assert {:error, _} = TenantFeatures.put(tenant, :specs, false, member)
    end

    elsewhere = create_tenant()
    stranger = create_user(%{current_tenant_id: elsewhere.id})
    assert {:error, _} = TenantFeatures.put(tenant, :specs, false, stranger)

    refute TenantFeatures.off?(tenant.id, :specs)
  end

  test "the assistant has its own switch, and an unknown id is refused", ctx do
    assert TenantFeatures.put(ctx.tenant, :assistant, false, ctx.admin) ==
             {:error, :assistant_settings}

    assert {:error, _} =
             Ash.update(ctx.tenant, %{feature: "nonsense", on?: false},
               action: :switch_feature,
               actor: ctx.admin
             )
  end

  # The action writes the ids out: `Tenant` cannot ask the registry.
  test "the action takes every stored id", %{tenant: tenant, admin: admin} do
    ids = TenantFeatures.stored_ids()

    # Each from the first copy of the row: a switch adds to what the row
    # holds when it is locked, not to what the caller read.
    switched =
      for id <- ids do
        {:ok, %Tenant{} = tenant} =
          Ash.update(tenant, %{feature: id, on?: false}, action: :switch_feature, actor: admin)

        tenant.features_off
      end

    assert List.last(switched) == Enum.sort(ids)
    refute "assistant" in ids
    assert length(ids) == length(TenantFeatures.all()) - 1
  end

  test "migrations are closed by their own switch, and by the pipelines'", ctx do
    {:ok, _} = TenantFeatures.put(ctx.tenant, :pipelines, false, ctx.admin)
    assert TenantFeatures.page_off(ctx.tenant.id, "/migrations/1") == :pipelines
    {:ok, _} = TenantFeatures.put(ctx.tenant, :migrations, false, ctx.admin)
    assert TenantFeatures.page_off(ctx.tenant.id, "/migrations") == :migrations
  end

  test "a page is closed by its feature, a document only by both of its", ctx do
    {:ok, _} = TenantFeatures.put(ctx.tenant, :requests, false, ctx.admin)
    assert TenantFeatures.page_off(ctx.tenant.id, "/requests/new") == :requests
    assert TenantFeatures.page_off(ctx.tenant.id, "/work") == :requests
    assert TenantFeatures.page_off(ctx.tenant.id, "/documents/1") == nil
    assert TenantFeatures.page_off(ctx.tenant.id, "/monitor") == nil
    assert TenantFeatures.page_off(ctx.tenant.id, "/") == nil
    assert TenantFeatures.page_off(ctx.tenant.id, "/migrations") == nil

    {:ok, _} = TenantFeatures.put(ctx.tenant, :systems, false, ctx.admin)
    assert TenantFeatures.page_off(ctx.tenant.id, "/documents/1") == :requests
  end

  test "a cache that missed the switch takes it from the announcement", ctx do
    {:ok, _} = TenantFeatures.put(ctx.tenant, :tests, false, ctx.admin)
    table = :"features_cache_#{System.unique_integer([:positive])}"

    cache =
      start_supervised!({SettingsCache, name: table, table_name: table, skip_initial_load: true})

    Sandbox.allow(Alternera.Repo, self(), cache)
    send(cache, {:tenant_features_changed, ctx.tenant.id, :tests, false})
    :sys.get_state(cache)

    assert [{_, %{features_off: ["simulator", "tests"]}}] =
             :ets.lookup(table, {:settings, to_string(ctx.tenant.id)})
  end

  test "turning Pipelines on again is dated, turning it on twice is not", ctx do
    assert {:ok, %{pipelines_on_at: nil}} =
             TenantFeatures.put(ctx.tenant, :pipelines, true, ctx.admin)

    {:ok, _} = TenantFeatures.put(ctx.tenant, :pipelines, false, ctx.admin)
    {:ok, %{pipelines_on_at: at}} = TenantFeatures.put(ctx.tenant, :pipelines, true, ctx.admin)
    assert %DateTime{} = at

    assert {:ok, %{pipelines_on_at: ^at}} =
             TenantFeatures.put(ctx.tenant, :pipelines, true, ctx.admin)
  end

  describe "Releases" do
    test "is turned off while nothing of it decides traffic", ctx do
      assert TenantFeatures.releases_in_use(ctx.tenant.id) == {:ok, nil}
      assert {:ok, _} = TenantFeatures.put(ctx.tenant, :releases, false, ctx.admin)

      # And then neither way into a release is open.
      assert {:error, _} = Releases.turn_on(ctx.tenant, ctx.admin)
      refute Ash.get!(Tenant, ctx.tenant.id, authorize?: false).release_control

      assert {:error, _} =
               EnvironmentReleases.activate(
                 ctx.tenant.id,
                 Ash.UUID.generate(),
                 environment!(ctx.tenant, "QA").id,
                 ctx.admin
               )
    end

    test "stays on while release control is on", ctx do
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.admin)

      assert TenantFeatures.releases_in_use(tenant.id) ==
               {:ok, %{control?: true, environments: []}}

      assert TenantFeatures.put(tenant, :releases, false, ctx.admin) ==
               {:error, :releases_in_use}

      refute TenantFeatures.off?(tenant.id, :releases)

      {:ok, tenant} = Releases.turn_off(tenant, ctx.admin)
      assert {:ok, _} = TenantFeatures.put(tenant, :releases, false, ctx.admin)
    end

    # What another admin does between the check and the write: the caches
    # still say what was true before, the row decides.
    test "each side is refused by the row, not by what the caches say", ctx do
      {:ok, _} = TenantFeatures.put(ctx.tenant, :releases, false, ctx.admin)

      assert {:error, %Ash.Error.Invalid{}} =
               Ash.update(ctx.tenant, %{release_control: true},
                 action: :set_release_control,
                 actor: ctx.admin
               )

      assert TenantFeatures.hold_releases_on(ctx.tenant.id) == {:error, :releases_off}

      {:ok, tenant} = TenantFeatures.put(ctx.tenant, :releases, true, ctx.admin)
      assert TenantFeatures.hold_releases_on(tenant.id) == :ok
      {:ok, tenant} = Releases.turn_on(tenant, ctx.admin)

      assert {:error, %Ash.Error.Invalid{}} =
               Ash.update(tenant, %{feature: "releases", on?: false},
                 action: :switch_feature,
                 actor: ctx.admin
               )
    end

    test "a tenant that is gone is refused, and the log says so" do
      raise_module_level(TenantFeatures, :warning)
      id = Ecto.UUID.generate()

      log =
        capture_log(fn ->
          assert TenantFeatures.hold_releases_on(id) == {:error, :releases_off}
        end)

      assert log =~ "Tenant #{id} is gone"
    end

    test "stays on while an environment runs a release", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "Orders",
        host_pattern: "orders.example.com",
        enabled: true,
        priority: 1,
        conditions: []
      })

      qa = environment!(ctx.tenant, "QA")
      # One that takes releases and has none serves what is saved.
      assert TenantFeatures.releases_in_use(ctx.tenant.id) == {:ok, nil}

      {:ok, release} = Releases.create(ctx.tenant.id, ctx.admin)
      {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, qa.id, ctx.admin)

      assert TenantFeatures.releases_in_use(ctx.tenant.id) ==
               {:ok, %{control?: false, environments: ["QA"]}}

      assert TenantFeatures.put(ctx.tenant, :releases, false, ctx.admin) ==
               {:error, :releases_in_use}
    end

    test "closes the Pipelines page's Releases tab and nothing else of it", ctx do
      {:ok, _} = TenantFeatures.put(ctx.tenant, :releases, false, ctx.admin)
      id = ctx.tenant.id

      assert TenantFeatures.page_off(id, "/pipelines", "pipelines_tab=releases") == :releases
      assert TenantFeatures.page_off(id, "/pipelines", "pipelines_tab=apis") == nil
      assert TenantFeatures.page_off(id, "/pipelines") == nil

      {:ok, _} = TenantFeatures.put(ctx.tenant, :pipelines, false, ctx.admin)
      assert TenantFeatures.page_off(id, "/pipelines", "pipelines_tab=releases") == :pipelines
    end
  end

  defp environment!(tenant, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name, source: :releases}, tenant: tenant.id)
    |> Ash.create!(authorize?: false)
  end
end
