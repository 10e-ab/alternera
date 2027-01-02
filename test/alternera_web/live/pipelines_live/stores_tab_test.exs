defmodule AlterneraWeb.PipelinesLive.StoresTabTest do
  @moduledoc """
  The Stores tab of the Pipelines page (spec 062, T025;
  `/pipelines?pipelines_tab=stores`): the tenant's named stores on this
  instance with their counters and settings, a key lookup that never shows
  a secret store's value, delete key, clear store and the settings form,
  the writes for tenant admins only. Also the tab switch and the redirect
  from the old `/stores` address.

  The store tables are global and keyed by tenant, so every test has a
  tenant of its own.
  """
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.CacheEntryFixtures
  alias Alternera.InstanceIdentity
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.StoreConfig
  alias AlterneraWeb.PipelinesLive.StoresTab

  @tab_path "/pipelines?pipelines_tab=stores"
  @tab "#pipelines-stores-tab"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    on_exit(fn -> Store.drop_tenant(tenant.id) end)
    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp put!(tenant, store, key, value) do
    assert :ok = Store.put(tenant.id, {:named, store}, key, value)
  end

  defp row(name), do: "#pipelines-store-row-#{StoresTab.dom_key(name)}"

  defp open(view, name) do
    view |> element("#pipelines-store-open-#{StoresTab.dom_key(name)}") |> render_click()
  end

  defp look_up(view, key) do
    view |> form("#pipelines-store-lookup-form", lookup: %{key: key}) |> render_submit()
  end

  test "lists the stores this instance holds, with the instance and counters", ctx do
    put!(ctx.tenant, "tokens", "a", "one")
    put!(ctx.tenant, "tokens", "b", "two")
    put!(ctx.tenant, "flags.v1", "x", true)

    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, "#{@tab} a[data-help-topic=stores]")
    assert has_element?(view, "#pipelines-stores-instance-note", InstanceIdentity.id())
    assert has_element?(view, "#pipelines-stores-refresh")
    assert has_element?(view, "#pipelines-stores-total-entries", "3")
    assert has_element?(view, "#{row("tokens")} td[data-col=entries]", "2")
    assert has_element?(view, "#{row("flags.v1")} td[data-col=entries]", "1")
    assert has_element?(view, "#pipelines-stores-private-empty")
    # The pipelines list is not drawn on this tab.
    refute has_element?(view, "#pipelines-filter-form")
  end

  describe "cache containers" do
    defp put_private!(tenant, pipeline_id, container_id, version \\ "V1") do
      ref = {:private, pipeline_id, version, container_id}
      assert :ok = Store.put(tenant.id, ref, "k", "v")
    end

    defp private_row(pipeline_id, container_id, version \\ "V1"),
      do: "#pipelines-stores-private-row-#{pipeline_id}-#{version}-#{container_id}"

    test "each version of a container is a row of its own, named by its version", ctx do
      gone = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Old cache"})
      Ash.destroy!(gone, authorize?: false, tenant: ctx.tenant.id)

      put_private!(ctx.tenant, gone.id, "responses", "V1")
      put_private!(ctx.tenant, gone.id, "responses", "V2")

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(
               view,
               "#{private_row(gone.id, "responses", "V1")} td[data-col=pipeline]",
               "V1"
             )

      assert has_element?(
               view,
               "#{private_row(gone.id, "responses", "V2")} td[data-col=pipeline]",
               "V2"
             )

      ids =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#pipelines-stores-private-table tbody tr")
        |> LazyHTML.attribute("id")

      assert length(ids) == 2
      assert ids == Enum.uniq(ids)
    end

    test "name the pipeline, link it to its editor and keep the id as the tooltip", ctx do
      pipeline = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Catalog cache"})

      gone = insert_pipeline(%{tenant_id: ctx.tenant.id, name: "Old cache"})
      Ash.destroy!(gone, authorize?: false, tenant: ctx.tenant.id)

      unknown = Ecto.UUID.generate()

      put_private!(ctx.tenant, pipeline.id, "cache-1")
      put_private!(ctx.tenant, gone.id, "cache-1")
      put_private!(ctx.tenant, unknown, "cache-2")

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      cell = "#{private_row(pipeline.id, "cache-1")} td[data-col=pipeline]"
      assert has_element?(view, "#{cell}[title='#{pipeline.id}']")

      assert has_element?(
               view,
               "#{cell} a[href^='/pipelines/#{pipeline.id}/flow']",
               "Catalog cache"
             )

      assert has_element?(view, "#{cell} a[href*='tenant_id=#{ctx.tenant.id}']")
      assert has_element?(view, cell, "V1")

      gone_cell = "#{private_row(gone.id, "cache-1")} td[data-col=pipeline]"
      assert has_element?(view, gone_cell, "Old cache")
      assert has_element?(view, gone_cell, "(deleted)")
      refute has_element?(view, "#{gone_cell} a")

      unknown_cell = "#{private_row(unknown, "cache-2")} td[data-col=pipeline]"
      assert has_element?(view, unknown_cell, unknown)
      refute has_element?(view, "#{unknown_cell} a")
    end
  end

  test "Refresh shows entries written since the tab opened", ctx do
    {:ok, view, _html} = live(ctx.conn, @tab_path)
    assert has_element?(view, "#pipelines-stores-empty")

    put!(ctx.tenant, "later", "k", 1)
    view |> element("#pipelines-stores-refresh") |> render_click()

    assert has_element?(view, "#{row("later")} td[data-col=entries]", "1")
  end

  test "a StoreConfig row without entries is listed with its settings summary", ctx do
    {:ok, _} =
      StoreConfig.upsert(ctx.tenant.id, "configured", %{max_entries: 20},
        authorize?: false,
        tenant: ctx.tenant.id
      )

    {:ok, view, _html} = live(ctx.conn, @tab_path)

    assert has_element?(view, row("configured"), "20 entries")
    assert has_element?(view, "#{row("configured")} td[data-col=entries]", "0")
  end

  test "lookup shows a value as JSON, and a miss says so", ctx do
    put!(ctx.tenant, "users", "u1", %{"name" => "Ada", "roles" => ["admin"]})

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open(view, "users")

    assert has_element?(view, "#pipelines-store-keys [data-key=u1]")

    look_up(view, "u1")
    assert has_element?(view, "#pipelines-store-lookup-value", ~s("name": "Ada"))

    assert has_element?(
             view,
             "#pipelines-store-lookup-value-find[data-target-id='pipelines-store-lookup-value']"
           )

    look_up(view, "nope")
    assert has_element?(view, "#pipelines-store-lookup-miss")
  end

  test "lookup shows a cache container's $cache/ entry as JSON", ctx do
    key = "$cache/sales-classification-nodes/SALESCLASSIFICATIONS"
    CacheEntryFixtures.put_container_entry!(ctx.tenant.id, "erp-sapi", key)

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open(view, "erp-sapi")
    look_up(view, key)

    assert has_element?(view, "#pipelines-store-lookup-value", ~s("X-New"))
    assert has_element?(view, "#pipelines-store-lookup-value", ~s("binary_bytes"))
  end

  test "lookup cuts a large value's JSON and says so", ctx do
    put!(ctx.tenant, "big", "k", String.duplicate("a", 100_000))

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open(view, "big")
    look_up(view, "k")

    assert has_element?(view, "#pipelines-store-lookup-truncated", "Showing the first")
    refute render(view) =~ String.duplicate("a", 70_000)

    put!(ctx.tenant, "big", "small", "b")
    look_up(view, "small")
    refute has_element?(view, "#pipelines-store-lookup-truncated")
  end

  test "a secret store never shows the value", ctx do
    {:ok, _} =
      StoreConfig.upsert(ctx.tenant.id, "creds", %{secret: true},
        authorize?: false,
        tenant: ctx.tenant.id
      )

    put!(ctx.tenant, "creds", "partner", "s3cr3t-token")

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    assert has_element?(view, "#pipelines-store-secret-#{StoresTab.dom_key("creds")}")

    open(view, "creds")
    html = look_up(view, "partner")

    assert has_element?(view, "#pipelines-store-lookup-secret", "secret")
    refute has_element?(view, "#pipelines-store-lookup-value")
    refute html =~ "s3cr3t-token"
  end

  test "an admin deletes a key and clears a store", ctx do
    put!(ctx.tenant, "seen", "k1", 1)
    put!(ctx.tenant, "seen", "k2", 2)

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open(view, "seen")

    view
    |> element("#pipelines-store-keys [data-key=k1] button[phx-click=delete_key]")
    |> render_click()

    assert Store.lookup(ctx.tenant.id, {:named, "seen"}, "k1") == :miss
    refute has_element?(view, "#pipelines-store-keys [data-key=k1]")
    assert has_element?(view, "#pipelines-store-keys [data-key=k2]")

    # A local store's entries are this instance's.
    assert has_element?(
             view,
             ~s(#pipelines-store-clear[data-confirm="Remove every entry of seen on this instance?"])
           )

    view |> element("#pipelines-store-clear") |> render_click()

    assert Store.lookup(ctx.tenant.id, {:named, "seen"}, "k2") == :miss
    assert has_element?(view, "#pipelines-store-keys-empty", "No entries on this instance.")
  end

  test "an admin saves a store's settings; blank fields are nil", ctx do
    put!(ctx.tenant, "cfg", "k", "v")

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open(view, "cfg")

    view
    |> form("#pipelines-store-config-form",
      config: %{
        default_ttl_seconds: "60",
        max_entries: "",
        max_value_bytes: "4096",
        max_bytes: "",
        secret: "true",
        description: "Seen paths"
      }
    )
    |> render_submit()

    assert {:ok, config} =
             StoreConfig.get_by_name(ctx.tenant.id, "cfg",
               authorize?: false,
               tenant: ctx.tenant.id
             )

    assert config.default_ttl_seconds == 60
    assert config.max_entries == nil
    assert config.max_value_bytes == 4096
    assert config.secret
    assert config.description == "Seen paths"

    # An existing row is updated: clearing the TTL stores nil.
    view
    |> form("#pipelines-store-config-form", config: %{default_ttl_seconds: "", secret: "false"})
    |> render_submit()

    assert {:ok, config} =
             StoreConfig.get_by_name(ctx.tenant.id, "cfg",
               authorize?: false,
               tenant: ctx.tenant.id
             )

    assert config.default_ttl_seconds == nil
    assert config.max_value_bytes == 4096
    refute config.secret
  end

  test "a value the resource refuses shows the reason", ctx do
    put!(ctx.tenant, "bad", "k", "v")

    {:ok, view, _html} = live(ctx.conn, @tab_path)
    open(view, "bad")

    view
    |> form("#pipelines-store-config-form", config: %{max_entries: "abc"})
    |> render_submit()

    assert has_element?(view, "#pipelines-store-config-form", "whole number")

    assert {:ok, nil} =
             StoreConfig.get_by_name(ctx.tenant.id, "bad",
               authorize?: false,
               tenant: ctx.tenant.id
             )
  end

  describe "a synchronized store" do
    alias Alternera.Licensing

    defp stored(tenant, name) do
      {:ok, config} =
        StoreConfig.get_by_name(tenant.id, name, authorize?: false, tenant: tenant.id)

      config
    end

    test "with the licence an admin makes a store synchronized and the list says so", ctx do
      Licensing.put_test_override(:features, %{synchronized_store: true})
      put!(ctx.tenant, "shared", "k", "v")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "shared")

      assert has_element?(view, "#pipelines-store-config-kind-local[aria-checked=true]")
      refute has_element?(view, "#pipelines-store-config-kind-synchronized[disabled]")
      refute has_element?(view, "#pipelines-store-config-on-unavailable-field")
      refute has_element?(view, "#pipelines-store-config-synchronized-unlicensed")

      view |> element("#pipelines-store-config-kind-synchronized") |> render_click()

      assert has_element?(view, "#pipelines-store-config-kind-synchronized[aria-checked=true]")
      assert has_element?(view, "#pipelines-store-config-on-unavailable-fail[aria-checked=true]")

      view |> element("#pipelines-store-config-on-unavailable-local") |> render_click()
      view |> form("#pipelines-store-config-form") |> render_submit()

      config = stored(ctx.tenant, "shared")
      assert config.kind == :synchronized
      assert config.on_unavailable == :local

      assert has_element?(view, "#pipelines-store-synchronized-#{StoresTab.dom_key("shared")}")
      # The reopened form shows the stored values.
      assert has_element?(view, "#pipelines-store-config-kind-synchronized[aria-checked=true]")
      assert has_element?(view, "#pipelines-store-config-on-unavailable-local[aria-checked=true]")
    end

    test "a local store shows no synchronized badge", ctx do
      put!(ctx.tenant, "plain", "k", "v")
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      assert has_element?(view, row("plain"))
      refute has_element?(view, "#pipelines-store-synchronized-#{StoresTab.dom_key("plain")}")
    end

    test "without the licence Synchronized is disabled and a posted one is refused", ctx do
      Licensing.put_test_override(:features, %{synchronized_store: false})
      put!(ctx.tenant, "solo", "k", "v")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "solo")

      assert has_element?(view, "#pipelines-store-config-kind-synchronized[disabled]")
      refute has_element?(view, "#pipelines-store-config-kind-local[disabled]")
      assert has_element?(view, "#pipelines-store-config-synchronized-unlicensed")

      # The click handler refuses it as well as the disabled button.
      view
      |> element("#pipelines-store-config-kind-local")
      |> render_click(%{"choice" => "synchronized"})

      assert has_element?(view, "#pipelines-store-config-kind-local[aria-checked=true]")

      # A crafted post is refused by the resource.
      view
      |> with_target(@tab)
      |> render_submit("save_config", %{"config" => %{"kind" => "synchronized"}})

      assert has_element?(view, "#pipelines-store-config-error")
      assert stored(ctx.tenant, "solo") == nil
    end

    test "a value outside the choices is refused", ctx do
      Licensing.put_test_override(:features, %{synchronized_store: true})
      put!(ctx.tenant, "odd", "k", "v")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "odd")

      view
      |> with_target(@tab)
      |> render_submit("save_config", %{"config" => %{"kind" => "everywhere"}})

      assert has_element?(view, "#pipelines-store-config-form", "Kind cannot be")
      assert stored(ctx.tenant, "odd") == nil
    end

    test "without the licence a synchronized store can still be set back to Local", ctx do
      Licensing.put_test_override(:features, %{synchronized_store: false})

      {:ok, _} =
        StoreConfig.upsert(
          ctx.tenant.id,
          "lapsed",
          %{kind: :synchronized, on_unavailable: :local},
          authorize?: false,
          tenant: ctx.tenant.id
        )

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      assert has_element?(view, "#pipelines-store-synchronized-#{StoresTab.dom_key("lapsed")}")
      open(view, "lapsed")

      assert has_element?(
               view,
               "#pipelines-store-config-kind-synchronized[aria-checked=true][disabled]"
             )

      view |> element("#pipelines-store-config-kind-local") |> render_click()
      refute has_element?(view, "#pipelines-store-config-on-unavailable-field")
      view |> form("#pipelines-store-config-form") |> render_submit()

      assert stored(ctx.tenant, "lapsed").kind == :local
      refute has_element?(view, "#pipelines-store-synchronized-#{StoresTab.dom_key("lapsed")}")
    end
  end

  describe "a persistent store" do
    alias Alternera.Licensing

    defp persisted(tenant, name) do
      {:ok, config} =
        StoreConfig.get_by_name(tenant.id, name, authorize?: false, tenant: tenant.id)

      config
    end

    test "without the licence Persistent is disabled and the notice names its licence", ctx do
      Licensing.put_test_override(:features, %{synchronized_store: true, persistent_store: false})
      put!(ctx.tenant, "solo", "k", "v")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "solo")

      assert has_element?(view, "#pipelines-store-config-kind-persistent[disabled]")
      refute has_element?(view, "#pipelines-store-config-kind-synchronized[disabled]")
      assert has_element?(view, "#pipelines-store-config-persistent-unlicensed")
      refute has_element?(view, "#pipelines-store-config-synchronized-unlicensed")

      # The click handler refuses it as well as the disabled button.
      view
      |> element("#pipelines-store-config-kind-local")
      |> render_click(%{"choice" => "persistent"})

      assert has_element?(view, "#pipelines-store-config-kind-local[aria-checked=true]")
      refute has_element?(view, "#pipelines-store-config-persistent-fields")
    end

    test "with the licence an admin makes a store persistent and the list says so", ctx do
      Licensing.put_test_override(:features, %{synchronized_store: true, persistent_store: true})

      {:ok, _} =
        StoreConfig.upsert(ctx.tenant.id, "durable", %{},
          authorize?: false,
          tenant: ctx.tenant.id
        )

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "durable")

      refute has_element?(view, "#pipelines-store-config-kind-persistent[disabled]")
      refute has_element?(view, "#pipelines-store-config-unlicensed")
      refute has_element?(view, "#pipelines-store-config-persistent-fields")

      view |> element("#pipelines-store-config-kind-persistent") |> render_click()

      assert has_element?(view, "#pipelines-store-config-kind-persistent[aria-checked=true]")
      refute has_element?(view, "#pipelines-store-config-on-unavailable-field")
      assert has_element?(view, "#pipelines-store-config-when-full-refuse[aria-checked=true]")
      assert has_element?(view, "#pipelines-store-config-reads-memory[checked]")
      assert has_element?(view, "#pipelines-store-config-during-outage-read_only[checked]")
      refute has_element?(view, "#pipelines-store-config_read_cache_ms")

      view
      |> form("#pipelines-store-config-form", config: %{reads: "database"})
      |> render_change()

      assert has_element?(view, "#pipelines-store-config_read_cache_ms[value='1000']")

      view |> element("#pipelines-store-config-when-full-evict") |> render_click()

      view
      |> form("#pipelines-store-config-form",
        config: %{read_cache_ms: "250", during_outage: "read_write"}
      )
      |> render_submit()

      config = persisted(ctx.tenant, "durable")
      assert config.kind == :persistent
      assert config.when_full == :evict
      assert config.read_cache_ms == 250
      assert config.reads == :database
      assert config.during_outage == :read_write

      assert has_element?(view, "#pipelines-store-persistent-#{StoresTab.dom_key("durable")}")
      refute has_element?(view, "#pipelines-store-synchronized-#{StoresTab.dom_key("durable")}")
      # The reopened form shows the stored values.
      assert has_element?(view, "#pipelines-store-config-when-full-evict[aria-checked=true]")
      assert has_element?(view, "#pipelines-store-config_read_cache_ms[value='250']")
    end

    test "a read cache outside 0..60000 is refused on the form", ctx do
      Licensing.put_test_override(:features, %{persistent_store: true})

      {:ok, _} =
        StoreConfig.upsert(ctx.tenant.id, "bounded", %{kind: :persistent, reads: :database},
          authorize?: false,
          tenant: ctx.tenant.id
        )

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "bounded")

      view
      |> form("#pipelines-store-config-form", config: %{read_cache_ms: "60001"})
      |> render_submit()

      assert has_element?(view, "#pipelines-store-config-error", "Read cache")
      assert persisted(ctx.tenant, "bounded").read_cache_ms == 1_000
    end

    test "too large for memory says so, and is not offered what needs a copy", ctx do
      Licensing.put_test_override(:features, %{persistent_store: true})
      opts = [authorize?: false, tenant: ctx.tenant.id]
      attrs = %{kind: :persistent, reads: :database, during_outage: :refuse}
      {:ok, _} = StoreConfig.upsert(ctx.tenant.id, "huge", attrs, opts)
      for key <- ~w(a b c), do: put!(ctx.tenant, "huge", key, 1)

      # The tenant's own memory limit is the smaller one here.
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update_store, %{store_tenant_max_entries: 2})
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "huge")

      assert has_element?(view, "#pipelines-store-config-too-large", "it has 3 entries")
      assert has_element?(view, "#pipelines-store-config-reads-memory[disabled]")
      assert has_element?(view, "#pipelines-store-config-during-outage-read_only[disabled]")
      assert has_element?(view, "#pipelines-store-config-during-outage-read_write[disabled]")
      refute has_element?(view, "#pipelines-store-config-during-outage-refuse[disabled]")

      # Its other settings can be changed.
      view
      |> form("#pipelines-store-config-form", config: %{description: "Big"})
      |> render_submit()

      assert persisted(ctx.tenant, "huge").description == "Big"
    end

    test "does not say its entries are this instance's", ctx do
      Licensing.put_test_override(:features, %{persistent_store: true})

      {:ok, _} =
        StoreConfig.upsert(ctx.tenant.id, "durable", %{kind: :persistent},
          authorize?: false,
          tenant: ctx.tenant.id
        )

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "durable")

      assert has_element?(
               view,
               ~s(#pipelines-store-clear[data-confirm="Remove every entry of durable?"])
             )

      assert view |> element("#pipelines-store-keys-empty") |> render() =~ ~r/No entries\.\s*</
    end
  end

  describe "New store" do
    defp new_store(view, params) do
      view |> element("#pipelines-stores-new") |> render_click()
      assert has_element?(view, "#pipelines-store-new-form")

      view
      |> form("#pipelines-store-new-form", new_store: params)
      |> render_submit()
    end

    defp config(tenant, name) do
      StoreConfig.get_by_name(tenant.id, name, authorize?: false, tenant: tenant.id)
    end

    test "creates a store with the tenant defaults and opens it", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      assert has_element?(view, "#pipelines-stores-empty")

      new_store(view, %{name: "fresh"})

      assert {:ok, config} = config(ctx.tenant, "fresh")
      assert config.default_ttl_seconds == nil
      assert config.max_entries == nil
      assert config.max_value_bytes == nil
      assert config.max_bytes == nil
      refute config.secret
      assert config.description == nil

      assert has_element?(view, "#{row("fresh")} td[data-col=entries]", "0")
      refute has_element?(view, "#pipelines-store-new-form")
      assert has_element?(view, "#pipelines-store-panel[data-store=fresh]")
      assert has_element?(view, "#pipelines-store-config-form")
    end

    test "creates a store with its settings", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      new_store(view, %{
        name: "tuned",
        default_ttl_seconds: "60",
        max_entries: "10",
        max_value_bytes: "4096",
        max_bytes: "100000",
        secret: "true",
        description: "Partner tokens"
      })

      assert {:ok, config} = config(ctx.tenant, "tuned")
      assert config.default_ttl_seconds == 60
      assert config.max_entries == 10
      assert config.max_value_bytes == 4096
      assert config.max_bytes == 100_000
      assert config.secret
      assert config.description == "Partner tokens"

      assert has_element?(view, "#pipelines-store-secret-#{StoresTab.dom_key("tuned")}")
    end

    test "an invalid name is refused", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      new_store(view, %{name: "bad name!"})

      assert {:ok, nil} = config(ctx.tenant, "bad name!")
      assert has_element?(view, "#pipelines-store-new-form", "Name must be")
      assert has_element?(view, "#pipelines-store-new-form input[value='bad name!']")

      view |> form("#pipelines-store-new-form", new_store: %{name: ""}) |> render_submit()
      assert has_element?(view, "#pipelines-store-new-form", "Name must be")
      refute has_element?(view, "#pipelines-stores-table")
    end

    test "a name that exists is refused and the row is kept", ctx do
      {:ok, _} =
        StoreConfig.upsert(ctx.tenant.id, "taken", %{max_entries: 20},
          authorize?: false,
          tenant: ctx.tenant.id
        )

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      new_store(view, %{name: "taken", max_entries: "5"})

      assert has_element?(view, "#pipelines-store-new-form", "already exists")
      assert {:ok, %{max_entries: 20}} = config(ctx.tenant, "taken")
    end

    test "a number that is not whole is refused", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      new_store(view, %{name: "nums", max_entries: "abc"})

      assert has_element?(view, "#pipelines-store-new-form", "whole number")
      assert {:ok, nil} = config(ctx.tenant, "nums")
    end

    test "Cancel closes the form", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-stores-new") |> render_click()
      view |> element("#pipelines-store-new-cancel") |> render_click()

      refute has_element?(view, "#pipelines-store-new-form")
    end

    test "creates a store of the kind picked, not changed to it later", ctx do
      Alternera.Licensing.put_test_override(:features, %{
        synchronized_store: true,
        persistent_store: true
      })

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      view |> element("#pipelines-stores-new") |> render_click()

      assert has_element?(view, "#pipelines-store-new-kind-local[aria-checked=true]")
      refute has_element?(view, "#pipelines-store-new-persistent-fields")

      view
      |> form("#pipelines-store-new-form", new_store: %{name: "durable-from-start"})
      |> render_change()

      view |> element("#pipelines-store-new-kind-persistent") |> render_click()
      view |> element("#pipelines-store-new-when-full-evict") |> render_click()

      # The name typed before the click stays.
      assert has_element?(view, "#pipelines-store-new_name[value='durable-from-start']")
      assert has_element?(view, "#pipelines-store-new-reads-memory[checked]")
      assert has_element?(view, "#pipelines-store-new-during-outage-read_only[checked]")

      view
      |> form("#pipelines-store-new-form", new_store: %{reads: "database"})
      |> render_change()

      assert has_element?(view, "#pipelines-store-new_read_cache_ms[value='1000']")

      view
      |> form("#pipelines-store-new-form", new_store: %{read_cache_ms: "500"})
      |> render_submit()

      assert {:ok, config} = config(ctx.tenant, "durable-from-start")
      assert config.kind == :persistent
      assert config.when_full == :evict
      assert config.read_cache_ms == 500
      assert has_element?(view, "#pipelines-store-config-kind-persistent[aria-checked=true]")
    end

    test "after a refused submit, picking Persistent still shows its defaults", ctx do
      Alternera.Licensing.put_test_override(:features, %{persistent_store: true})

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      new_store(view, %{name: "bad name!"})
      assert has_element?(view, "#pipelines-store-new-form", "Name must be")

      view |> element("#pipelines-store-new-kind-persistent") |> render_click()

      assert has_element?(view, "#pipelines-store-new-reads-memory[checked]")
      assert has_element?(view, "#pipelines-store-new-during-outage-read_only[checked]")
      assert has_element?(view, "#pipelines-store-new-when-full-refuse[aria-checked=true]")
    end

    test "without the licences the other kinds are disabled and a click is refused", ctx do
      Alternera.Licensing.put_test_override(:features, %{
        synchronized_store: false,
        persistent_store: false
      })

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      view |> element("#pipelines-stores-new") |> render_click()

      assert has_element?(view, "#pipelines-store-new-kind-synchronized[disabled]")
      assert has_element?(view, "#pipelines-store-new-kind-persistent[disabled]")
      assert has_element?(view, "#pipelines-store-new-unlicensed")
      # Nothing to set back on a store that does not exist yet.
      refute has_element?(view, "#pipelines-store-new-unlicensed", "set back to Local")

      render_hook(with_target(view, @tab), "set_config_choice", %{
        "form" => "new",
        "field" => "kind",
        "choice" => "synchronized"
      })

      assert has_element?(view, "#pipelines-store-new-form", "synchronized store licence")
      assert has_element?(view, "#pipelines-store-new-kind-local[aria-checked=true]")

      new_store(view, %{name: "plain"})
      assert {:ok, %{kind: :local}} = config(ctx.tenant, "plain")
    end
  end

  describe "a member who is not a tenant admin" do
    setup %{conn: conn, tenant: tenant} do
      member = MaskingFixtures.member(tenant, "log_viewer")
      {:ok, conn: log_in_user(conn, member)}
    end

    test "cannot create a store", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      refute has_element?(view, "#pipelines-stores-new")

      tab = with_target(view, @tab)
      render_hook(tab, "new_store", %{})
      refute has_element?(view, "#pipelines-store-new-form")

      render_hook(tab, "create_store", %{"new_store" => %{"name" => "sneaky"}})

      assert {:ok, nil} =
               StoreConfig.get_by_name(ctx.tenant.id, "sneaky",
                 authorize?: false,
                 tenant: ctx.tenant.id
               )
    end

    test "reads but cannot write", ctx do
      put!(ctx.tenant, "ro", "k", %{"a" => 1})

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "ro")

      look_up(view, "k")
      assert has_element?(view, "#pipelines-store-lookup-value")

      refute has_element?(view, "#pipelines-store-clear")
      refute has_element?(view, "#pipelines-store-keys button[phx-click=delete_key]")
      refute has_element?(view, "#pipelines-store-config-save")
      assert has_element?(view, "#pipelines-store-config-form fieldset[disabled]")

      # Events pushed to the component anyway are refused.
      tab = with_target(view, @tab)
      render_hook(tab, "delete_key", %{"key" => "k"})
      render_hook(tab, "clear_store", %{"name" => "ro"})
      render_hook(tab, "save_config", %{"config" => %{"max_entries" => "5"}})

      assert {:ok, %{value: %{"a" => 1}}} = Store.lookup(ctx.tenant.id, {:named, "ro"}, "k")

      assert {:ok, nil} =
               StoreConfig.get_by_name(ctx.tenant.id, "ro",
                 authorize?: false,
                 tenant: ctx.tenant.id
               )
    end
  end

  describe "a developer" do
    setup %{conn: conn, tenant: tenant} do
      developer = MaskingFixtures.member(tenant, "developer")
      {:ok, conn: log_in_user(conn, developer)}
    end

    defp stored_config(tenant, name) do
      assert {:ok, config} =
               StoreConfig.get_by_name(tenant.id, name, authorize?: false, tenant: tenant.id)

      config
    end

    defp secret_store!(tenant, name) do
      assert {:ok, _config} =
               StoreConfig.upsert(tenant.id, name, %{secret: true},
                 authorize?: false,
                 tenant: tenant.id
               )
    end

    test "writes stores but sees both Secret checkboxes disabled, with the reason", ctx do
      secret_store!(ctx.tenant, "creds")

      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view |> element("#pipelines-stores-new") |> render_click()
      assert has_element?(view, "#pipelines-store-new_secret[disabled]")
      assert has_element?(view, "#pipelines-store-new-secret-hint", "Only a tenant admin")

      open(view, "creds")
      assert has_element?(view, "#pipelines-store-config-save")
      assert has_element?(view, "#pipelines-store-config_secret[disabled][checked]")
      assert has_element?(view, "#pipelines-store-config-secret-hint", "Only a tenant admin")
    end

    test "saving other settings of a secret store leaves it secret", ctx do
      secret_store!(ctx.tenant, "creds")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "creds")

      view
      |> form("#pipelines-store-config-form", config: %{max_entries: "7"})
      |> render_submit()

      config = stored_config(ctx.tenant, "creds")
      assert config.max_entries == 7
      assert config.secret
      assert has_element?(view, "#pipelines-store-config_secret[disabled][checked]")
    end

    test "a secret=false pushed by hand is ignored and the rest is saved", ctx do
      secret_store!(ctx.tenant, "creds")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "creds")

      view
      |> with_target(@tab)
      |> render_hook("save_config", %{
        "config" => %{"max_entries" => "9", "secret" => "false"}
      })

      config = stored_config(ctx.tenant, "creds")
      assert config.max_entries == 9
      assert config.secret
    end

    test "a secret=true pushed by hand does not mark a store", ctx do
      put!(ctx.tenant, "plain", "k", "v")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      open(view, "plain")

      view
      |> with_target(@tab)
      |> render_hook("save_config", %{"config" => %{"max_entries" => "3", "secret" => "true"}})

      config = stored_config(ctx.tenant, "plain")
      assert config.max_entries == 3
      refute config.secret
    end

    test "creates a store that is not secret, whatever is pushed", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)
      view |> element("#pipelines-stores-new") |> render_click()

      view
      |> with_target(@tab)
      |> render_hook("create_store", %{
        "new_store" => %{"name" => "sneaky", "secret" => "true", "max_entries" => "4"}
      })

      config = stored_config(ctx.tenant, "sneaky")
      assert config.max_entries == 4
      refute config.secret
      refute has_element?(view, "#pipelines-store-secret-#{StoresTab.dom_key("sneaky")}")
    end
  end

  describe "a tenant admin and the Secret mark" do
    test "the checkboxes are enabled, with no hint", ctx do
      put!(ctx.tenant, "cfg", "k", "v")

      {:ok, view, _html} = live(ctx.conn, @tab_path)
      view |> element("#pipelines-stores-new") |> render_click()
      assert has_element?(view, "#pipelines-store-new_secret:not([disabled])")
      refute has_element?(view, "#pipelines-store-new-secret-hint")

      open(view, "cfg")
      assert has_element?(view, "#pipelines-store-config_secret:not([disabled])")
      refute has_element?(view, "#pipelines-store-config-secret-hint")
    end
  end

  describe "the tab" do
    test "the pipelines page has a Stores tab and no Stores header link", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines")

      assert has_element?(view, "#pipelines-tabs button[phx-value-tab='stores']")
      refute has_element?(view, "#pipelines-stores-link")
      refute has_element?(view, @tab)
    end

    test "switching to the Stores tab patches pipelines_tab into the URL", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines")

      view
      |> element("#pipelines-tabs button[phx-value-tab='stores']")
      |> render_click()

      path = assert_patch(view)
      assert path =~ "pipelines_tab=stores"
      assert has_element?(view, @tab)
      refute has_element?(view, "#pipelines-filter-form")
    end

    test "switching back to the Pipelines tab drops pipelines_tab from the URL", ctx do
      {:ok, view, _html} = live(ctx.conn, @tab_path)

      view
      |> element("#pipelines-tabs button[phx-value-tab='pipelines']")
      |> render_click()

      path = assert_patch(view)
      refute path =~ "pipelines_tab"
      assert has_element?(view, "#pipelines-filter-form")
      refute has_element?(view, @tab)
    end
  end

  describe "the old /stores address" do
    test "redirects to the Stores tab", ctx do
      conn = get(ctx.conn, "/stores")
      assert redirected_to(conn, 302) == "/pipelines?pipelines_tab=stores"
    end

    test "keeps the tenant_id param", ctx do
      conn = get(ctx.conn, "/stores?tenant_id=#{ctx.tenant.id}")

      assert redirected_to(conn, 302) ==
               "/pipelines?pipelines_tab=stores&tenant_id=#{ctx.tenant.id}"
    end
  end
end
