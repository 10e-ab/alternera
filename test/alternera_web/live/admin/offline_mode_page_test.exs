defmodule AlterneraWeb.Admin.OfflineModePageTest do
  @moduledoc """
  Admin → Offline mode (`AlterneraWeb.Admin.OfflineModePage`): open to super
  admins only, the switch and the size saved through
  `SystemSettings.put_database_offline_mode/1`, the refusal without a key of
  the installation's own, and what the status says of each state.

  `async: false`: a save replaces the VM-global snapshot
  (`Alternera.DatabaseOfflineMode`), which every tenant's recording reads, and
  writes the singleton `installation_settings` row.
  """

  use AlterneraWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.DatabaseOfflineMode
  alias Alternera.Licensing
  alias Alternera.ScopedEnv
  alias Alternera.SystemSettings
  alias AlterneraWeb.Admin.OfflineModePage

  @path "/admin?admin_tab=offline_mode"
  @form "#offline-mode-form"
  @gb 1_073_741_824

  setup %{conn: conn} do
    # `put/1` tells the processes that follow the setting; `clear/0` does not.
    on_exit(fn ->
      DatabaseOfflineMode.put(DatabaseOfflineMode.defaults())
      DatabaseOfflineMode.clear()
    end)

    features(%{super_admin_bypass: true, multi_user: true})
    own_key()
    {:ok, conn: log_in_user(conn, create_user(%{is_super_admin: true}))}
  end

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  # For this test and the LiveView it opens; the VM's own key stays the public
  # one, so the health check and the spool stay off whatever is saved.
  defp own_key, do: key(:crypto.strong_rand_bytes(32))
  defp public_key, do: key("dev-only-cloak-key-32-bytes-long")

  defp key(key),
    do:
      ScopedEnv.put_test_override(Alternera.Vault,
        ciphers: [default: {Cloak.Ciphers.AES.GCM, tag: "AES.GCM.V2", key: key}]
      )

  defp open(conn) do
    {:ok, view, _html} = live(conn, @path)
    view
  end

  defp stored do
    {:ok, settings} = SystemSettings.read_database_offline_mode()
    settings
  end

  describe "who may open it" do
    test "a super admin, with its entry and help link", %{conn: conn} do
      view = open(conn)

      assert has_element?(view, "#admin-nav-offline_mode[aria-current='page']")
      assert has_element?(view, "#offline-mode-card a[href^='/docs/database-offline-mode']")
      assert has_element?(view, "#offline-mode-key-note", "CLOAK_KEY")
    end

    test "nobody else" do
      conn = log_in_user(build_conn(), create_user())
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, @path)
    end

    test "a super admin admitted to the System pages alone", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: true, assistant: true})
      view = open(conn)

      assert has_element?(view, "#offline-mode-card")
      refute has_element?(view, "#admin-nav-tenants")
    end
  end

  describe "the form" do
    test "is off with 10 GB at first", %{conn: conn} do
      view = open(conn)

      assert has_element?(view, "#offline-mode-enabled:not([checked]):not([disabled])")
      assert has_element?(view, "#offline-mode-size[value='10']")
      refute has_element?(view, "#offline-mode-public-key")
      refute has_element?(view, "#offline-mode-bar")
    end

    test "a save stores the switch and the size in bytes, and applies them", %{conn: conn} do
      view = open(conn)
      params = [offline_mode: %{enabled: "true", spool_max_gb: "2.5"}]

      view |> form(@form, params) |> render_change()
      assert has_element?(view, "#offline-mode-unsaved", "2 unsaved changes")

      view |> form(@form, params) |> render_submit()

      assert stored() == %{enabled: true, spool_max_bytes: round(2.5 * @gb)}
      assert DatabaseOfflineMode.settings() == stored()
      assert has_element?(view, "#offline-mode-enabled[checked]")
      refute has_element?(view, "#offline-mode-bar")
    end

    test "a size that is no number or under the least is refused", %{conn: conn} do
      view = open(conn)

      for {text, message} <- [
            {"a lot", "must be a number of GB"},
            {"-3", "must be a number of GB"},
            {"1e9", "must be a number of GB"},
            {"", "must be a number of GB"},
            {"0.05", "must be at least 100 MB"}
          ] do
        view |> form(@form, offline_mode: %{spool_max_gb: text}) |> render_submit()
        assert has_element?(view, "#offline-mode-size-error", message)
      end

      assert stored() == DatabaseOfflineMode.defaults()
    end

    test "a stored size that is no round number of GB is kept when only the switch is saved",
         %{conn: conn} do
      bytes = DatabaseOfflineMode.min_spool_bytes() + 1

      {:ok, _} =
        SystemSettings.put_database_offline_mode(%{enabled: false, spool_max_bytes: bytes})

      view = open(conn)

      view |> form(@form, offline_mode: %{enabled: "true"}) |> render_submit()
      assert stored() == %{enabled: true, spool_max_bytes: bytes}
    end

    test "Discard puts back what is stored, and leaving with changes asks", %{conn: conn} do
      view = open(conn)
      view |> form(@form, offline_mode: %{spool_max_gb: "4"}) |> render_change()

      view |> element("#admin-nav-email") |> render_click()
      assert has_element?(view, "#offline-mode-leave-question", "open Email")
      view |> element("#offline-mode-keep-editing") |> render_click()

      view |> element("#offline-mode-discard") |> render_click()
      assert has_element?(view, "#offline-mode-size[value='10']")
      refute has_element?(view, "#offline-mode-bar")
    end
  end

  describe "without a key of the installation's own" do
    test "the switch is disabled and says why; the size can be saved", %{conn: conn} do
      public_key()
      view = open(conn)

      assert has_element?(view, "#offline-mode-public-key", "CLOAK_KEY")
      assert has_element?(view, "#offline-mode-enabled[disabled]")
      refute has_element?(view, "#offline-mode-stored-on")

      view |> form(@form, offline_mode: %{spool_max_gb: "3"}) |> render_submit()
      assert stored() == %{enabled: false, spool_max_bytes: 3 * @gb}
    end

    test "a posted switch is not turned on", %{conn: conn} do
      public_key()
      view = open(conn)

      view
      |> element(@form)
      |> render_submit(%{"offline_mode" => %{"enabled" => "true", "spool_max_gb" => "3"}})

      refute stored().enabled
    end

    test "one that was turned on before shows off, and says so", %{conn: conn} do
      {:ok, _} =
        SystemSettings.put_database_offline_mode(%{enabled: true, spool_max_bytes: 3 * @gb})

      public_key()
      view = open(conn)

      assert has_element?(view, "#offline-mode-enabled[disabled]:not([checked])")
      assert has_element?(view, "#offline-mode-stored-on")
      refute has_element?(view, "#offline-mode-bar")
    end

    test "a key that went missing after the page opened is refused on save", %{conn: conn} do
      view = open(conn)
      public_key()

      view |> form(@form, offline_mode: %{enabled: "true"}) |> render_submit()

      refute stored().enabled
      assert has_element?(view, "#offline-mode-public-key")
      assert has_element?(view, "#offline-mode-enabled[disabled]")
    end
  end

  # Here and not with the other tests of that form, which run async: it takes
  # the global snapshot.
  test "a tenant's Spool to disk drops its note once the mode is on", %{conn: conn} do
    tenant = create_tenant()
    note = "#tenant-settings-database-outage-policy-offline-note"
    path = ~p"/tenants/#{tenant.id}?tenants_tab=settings"

    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, note)

    DatabaseOfflineMode.put(%{enabled: true, spool_max_bytes: @gb})
    {:ok, view, _html} = live(conn, path)
    refute has_element?(view, note)
  end

  describe "the status" do
    test "shows this node on the page, and is read again", %{conn: conn} do
      view = open(conn)
      row = "#offline-mode-nodes tr[data-node='#{node()}']"

      assert has_element?(view, row, "Not checked: offline mode is off")
      render_async(view)
      assert has_element?(view, row)
    end

    defp node_state(overrides) do
      Map.merge(
        %{
          node: :"a@10.0.0.1",
          database: %{active: true, state: :online, since: nil, reason: nil},
          spool: %{
            running: true,
            enabled: true,
            bytes: 0,
            rows: 0,
            max_bytes: 10 * @gb,
            blocked: nil,
            tenants: %{}
          },
          replay: %{state: :idle, stored: 0, expired: 0, refused: 0}
        },
        overrides,
        fn _key, one, other -> if is_map(one), do: Map.merge(one, other), else: other end
      )
    end

    defp status(state) do
      (&OfflineModePage.node_states/1)
      |> render_component(nodes: [state], timezone: "Etc/UTC")
      |> LazyHTML.from_fragment()
    end

    defp said(document, selector),
      do:
        document
        |> LazyHTML.query(selector)
        |> LazyHTML.text()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()

    test "a database that is online, with nothing on disk" do
      document = status(node_state(%{}))

      assert said(document, "[data-database='online']") == "Online"
      assert said(document, "[data-spool]") == "0 bytes of 10 GB No rows waiting"
      assert said(document, "[data-replay]") == "Nothing to store"
    end

    test "a database that is away: since when, why, and what waits" do
      document =
        status(
          node_state(%{
            database: %{state: :offline, since: ~U[2027-01-01 12:30:00Z], reason: "timed out"},
            spool: %{bytes: 3 * @gb, rows: 12_345},
            replay: %{state: {:waiting, :database}}
          })
        )

      offline = said(document, "[data-database='offline']")
      assert offline =~ "Offline"
      assert offline =~ "Since 2027-01-01 12:30"
      assert offline =~ "timed out"
      assert said(document, "[data-spool]") == "3 GB of 10 GB 12,345 rows waiting"
      assert said(document, "[data-replay]") == "Waiting for the database"
    end

    test "the file a node can start from, and that it did" do
      saved_at = ~U[2027-01-01 12:30:00Z]
      start = %{source: :database, saved_at: saved_at, bytes: 2_097_152, missing: []}

      document = status(node_state(%{start: start}))
      assert said(document, "[data-start-file]") == "As of 2027-01-01 12:30 2 MB, encrypted"

      started = %{start: %{start | source: {:snapshot, ~U[2027-01-01 11:00:00Z]}}}
      away = Map.put(started, :database, %{state: :offline})

      assert said(status(node_state(away)), "[data-started-from-file]") ==
               "Started without the database, from its file as of 2027-01-01 11:00"

      # The database is back: what it started from is no longer of interest.
      assert said(status(node_state(started)), "[data-started-from-file]") == ""

      none = %{start: %{start | saved_at: nil, bytes: 0}}
      assert said(status(node_state(none)), "[data-start-file]") =~ "None yet"

      # A node of a version without such a file, and one with the mode off.
      assert said(status(node_state(%{})), "[data-start-file]") == "—"
      off = %{start: start, database: %{active: false}}
      assert said(status(node_state(off)), "[data-start-file]") == "—"
    end

    test "a database that answers and cannot save" do
      document = status(node_state(%{database: %{state: :cannot_save, reason: "disk full"}}))
      assert said(document, "[data-database='cannot_save']") =~ "cannot save"
    end

    test "why the spool takes no more" do
      for {reason, words} <- [
            limit: "the limit is reached",
            disk_low: "too little free space",
            write_failed: "writing to the disk failed"
          ] do
        document = status(node_state(%{spool: %{blocked: reason}}))
        assert said(document, "[data-blocked='#{reason}']") =~ words
      end
    end

    test "each state of the replay, with its counts" do
      for {state, words} <- [
            {:idle, "Starting"},
            {:replaying, "Storing in the database"},
            {{:waiting, :buffers}, "in memory"},
            {{:waiting, :pool}, "connection"},
            {{:waiting, :processor}, "processor"}
          ] do
        document =
          status(
            node_state(%{
              spool: %{bytes: 1, rows: 1},
              replay: %{state: state, stored: 1_200, expired: 3, refused: 1}
            })
          )

        text = said(document, "[data-replay]")
        assert text =~ words
        assert text =~ "1,200 stored, 3 past their retention"
        assert text =~ "1 refused by the database"
      end
    end

    test "with the mode off, the spool only while something is on disk" do
      off = %{database: %{active: false}, spool: %{enabled: false}}
      document = status(node_state(off))

      assert said(document, "[data-database='off']") =~ "Not checked"
      assert Enum.empty?(LazyHTML.query(document, "[data-spool]"))

      left = put_in(off, [:spool, :bytes], 1_048_576)
      assert said(status(node_state(left)), "[data-spool]") =~ "1 MB of 10 GB"
    end

    test "a node that does not answer" do
      assert said(status({:"b@10.0.0.2", :no_answer}), "tr[data-node='b@10.0.0.2']") =~
               "did not answer"
    end
  end
end
