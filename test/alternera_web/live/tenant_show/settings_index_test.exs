defmodule AlterneraWeb.TenantShow.SettingsIndexTest do
  @moduledoc """
  The index behind Find a setting is written out by hand
  (`TenantShow.SettingsIndex`), so this renders every settings form and holds
  the index to it: a field that is drawn is listed, under the label and the
  card it has on the page. The values it gives never carry a secret, and a
  page or card the tenant does not have is not in it.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Licensing
  alias AlterneraWeb.TenantShow.SettingsIndex
  alias AlterneraWeb.TenantShow.SettingsTab

  @modes %{
    assistant: :licensed,
    rate_limits: :licensed,
    environments: :licensed,
    simulator: :licensed,
    releases: :licensed
  }

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp doc(conn, tenant, tab) do
    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=#{tab}")
    view |> render() |> LazyHTML.from_fragment()
  end

  defp update!(tenant, params), do: Tenant.update!(tenant, params, authorize?: false)

  defp by_id(tenant, modes \\ @modes),
    do: tenant |> SettingsIndex.entries(modes) |> Map.new(&{&1.id, &1})

  # Every field a page draws: `{field, card id, label}`.
  defp drawn(document) do
    for card <- LazyHTML.query(document, "#tenant-page-content section[id]"),
        [card_id] = LazyHTML.attribute(card, "id"),
        row <- LazyHTML.query(card, "[data-setting]"),
        [fields] = LazyHTML.attribute(row, "data-setting"),
        field = fields |> String.split() |> hd(),
        not String.starts_with?(field, "__") do
      label =
        row
        |> LazyHTML.query("label, span[id$='-label']")
        |> Enum.at(0)
        |> LazyHTML.text()
        |> String.replace(~r/\s+/, " ")
        |> String.trim()

      {field, card_id, label}
    end
  end

  test "every field of the settings forms is listed, on its card and by its label",
       %{conn: conn, tenant: tenant} do
    listed =
      Map.new(SettingsIndex.form_fields(), fn {_section, card, _title, field, label} ->
        {field, {card, label}}
      end)

    # The two recording lists, the bridge list and what a full disk does are
    # drawn one at a time.
    first = Enum.flat_map(SettingsTab.pages(), &drawn(doc(conn, tenant, &1)))

    tenant =
      update!(tenant, %{
        recording_mode: :record_selected,
        database_outage_policy: :spool,
        protocol_bridging: :explicit,
        allowed_protocol_bridges: [:h2_h2]
      })

    drawn = Enum.uniq(first ++ drawn(doc(conn, tenant, "settings")))
    assert length(drawn) > 70

    for {field, card, label} <- drawn do
      assert {^card, listed_label} = Map.get(listed, field, {:not_listed, field})
      # A label may carry its group before it ("HTTP/2: Idle timeout (ms)").
      assert String.downcase(listed_label) =~ String.downcase(label)
    end

    not_drawn = Map.keys(listed) -- Enum.map(drawn, &elem(&1, 0))
    assert not_drawn == []
  end

  test "a choice's words are the ones its field shows", %{conn: conn, tenant: tenant} do
    document = doc(conn, tenant, "settings")

    for {field, words} <- SettingsIndex.choices(),
        options = LazyHTML.query(document, "select[name='form[#{field}]'] option"),
        not Enum.empty?(options) do
      shown =
        Map.new(options, fn option ->
          [value] = LazyHTML.attribute(option, "value")
          {value, option |> LazyHTML.text() |> String.trim()}
        end)

      assert Enum.sort(Map.keys(shown)) == Enum.sort(Map.keys(words))
      for {value, word} <- words, do: assert(String.starts_with?(shown[value], word))
    end
  end

  test "every assistant and key exchange setting is listed", %{conn: conn, tenant: tenant} do
    listed = tenant |> SettingsIndex.entries(@modes) |> Enum.map(& &1.field)
    fields = for {field, _card, _label} <- drawn(doc(conn, tenant, "assistant")), do: field

    assert length(fields) > 10
    assert fields -- listed == []
  end

  test "each card a result opens is on its page", %{conn: conn, tenant: tenant} do
    entries = SettingsIndex.entries(tenant, @modes)

    # Cards that are not in the first render: the page loads them after it.
    for {tab, entries} <- Enum.group_by(entries, & &1.tab), tab != "simulator" do
      document = doc(conn, tenant, tab)

      for %{card: card} when is_binary(card) <- entries do
        assert Enum.count(LazyHTML.query(document, "##{card}")) == 1, "#{tab} has no ##{card}"
      end
    end
  end

  test "names the navigation's entries as the navigation does", %{conn: conn, tenant: tenant} do
    document = doc(conn, tenant, "overview")

    for {tab, _group, label} <- SettingsIndex.tabs(),
        entry = LazyHTML.query(document, "[phx-value-tab='#{tab}']"),
        not Enum.empty?(entry) do
      assert LazyHTML.text(entry) =~ label
    end
  end

  test "a new tenant has everything at its default", %{tenant: tenant} do
    assert for(entry <- SettingsIndex.entries(tenant, @modes), entry.not_default?, do: entry.id) ==
             []
  end

  test "says the value in words, and what is not the default", %{tenant: tenant} do
    entries =
      tenant
      |> update!(%{
        retry_policy: :all_methods,
        read_timeout_ms: 45_000,
        body_match_max_bytes: 131_072,
        ssl_verification_mode: :verify_none,
        mask_headers: ["x-a", "x-b"]
      })
      |> by_id()

    assert %{value: "All methods", not_default?: true} = entries["proxy.retry_policy"]
    assert %{value: "45,000", not_default?: true} = entries["pool_tuning.read_timeout_ms"]
    assert %{value: "128 KiB", not_default?: true} = entries["proxy.body_match_max_bytes"]
    assert %{value: "x-a, x-b", not_default?: true} = entries["masking.mask_headers"]
    assert %{value: "No verification", not_default?: true} = entries["ssl_verification_mode"]
    assert %{value: "16", not_default?: false} = entries["pool_tuning.streaming_h1_pool_size"]
    assert %{value: "No limit"} = entries["rate_limits.rate_limit_http_per_second"]
  end

  test "the default typed out is the default", %{tenant: tenant} do
    entries = tenant |> update!(%{streaming_h1_pool_size: 16}) |> by_id()
    refute entries["pool_tuning.streaming_h1_pool_size"].not_default?
  end

  test "a field another one hides goes to the one that decides", %{tenant: tenant} do
    assert %{reveal: "recording_mode", note: "Used while only selected" <> _} =
             by_id(tenant)["proxy.recorded_hosts"]

    assert %{reveal: "ignored_hosts", note: nil} = by_id(tenant)["proxy.ignored_hosts"]
  end

  test "a stored key is never in an entry", %{tenant: tenant, user: user} do
    secret = "sk-ant-never-shown-#{System.unique_integer([:positive])}"
    assert by_id(tenant)["assistant.anthropic_api_key"].value == "none"

    {:ok, _settings} = TenantConfig.put(tenant.id, %{"anthropic_api_key" => secret}, user)

    entries = SettingsIndex.entries(tenant, @modes)
    refute inspect(entries, limit: :infinity, printable_limit: :infinity) =~ secret
    assert Enum.find(entries, &(&1.id == "assistant.anthropic_api_key")).value == "stored"
  end

  test "leaves out what the tenant does not have", %{tenant: tenant} do
    hidden = Map.new(@modes, fn {mode, _shown} -> {mode, :hidden} end)
    tabs = tenant |> SettingsIndex.entries(hidden) |> Enum.map(& &1.tab) |> Enum.uniq()

    for tab <- ~w(assistant assistant_recipes rate_limits environments simulator git_repository),
        do: refute(tab in tabs)

    Licensing.put_test_override(:features, %{advanced_staleness: false, version_history: false})
    entries = by_id(tenant)
    refute Map.has_key?(entries, "testing.staleness_sample_size")
    refute Map.has_key?(entries, "page.history")
    assert Map.has_key?(entries, "testing.mock_staleness_enabled")
  end

  describe "search/2" do
    test "needs every word, in any order, and groups by page", %{tenant: tenant} do
      entries = SettingsIndex.entries(tenant, @modes)

      assert [{"performance", "Operations", "Performance", found}] =
               SettingsIndex.search(entries, "  TIMEOUT read ")

      assert hd(found).label == "Read timeout (ms)"
      assert SettingsIndex.search(entries, "   ") == []
      assert SettingsIndex.search(entries, "nothing-has-this-name") == []
    end

    test "a label's match comes before a match elsewhere", %{tenant: tenant} do
      entries = SettingsIndex.entries(tenant, @modes)
      groups = SettingsIndex.search(entries, "retry")
      {_tab, _group, _label, found} = List.keyfind(groups, "settings", 0)
      assert hd(found).label == "HTTP retry policy"
    end
  end
end
