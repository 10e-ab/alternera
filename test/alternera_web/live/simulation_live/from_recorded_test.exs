defmodule AlterneraWeb.SimulationLive.FromRecordedTest do
  @moduledoc """
  A simulation made of recorded traffic on its page alone: a request picked
  from it, and a mock of the answer it got.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers, only: [log_in_user: 2]
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.Proxy.HttpExchange
  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.SavedRequest
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Test

  @secret "not-to-be-shown"

  setup %{conn: conn} do
    ctx =
      simulating(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: []
      })

    kim = MaskingFixtures.member(ctx.tenant, "developer", %{name: "Kim"})
    Map.merge(%{ctx | developer: kim}, %{conn: log_in_user(conn, kim)})
  end

  defp exchange(ctx, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          method: "POST",
          url: "http://shop.example.com/orders?token=#{@secret}",
          status_code: 201,
          client_ip: "127.0.0.1",
          client_protocol: "HTTP/1.1",
          request_headers: %{
            "Authorization" => @secret,
            "Content-Length" => "9",
            "Content-Type" => "application/json",
            "alternera-test-create" => "mock"
          },
          request_text_body: ~s({"n": 1}),
          request_storage_type: :inline_text,
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"id": 1042}),
          response_body_size: 12,
          response_storage_type: :inline_text,
          response_content_type: "application/json",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp open(ctx, id \\ "new") do
    {:ok, view, _html} = live(ctx.conn, "/tests/simulations/#{id}")
    view
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()

  defp open_recorded(view) do
    click(view, "#simulation-add-request")
    click(view, "#simulation-requests-tabs button[phx-value-tab=recorded]")
    render_async(view, 5_000)
  end

  defp pick(view, exchange, name) do
    open_recorded(view)
    click(view, "#simulation-recorded-choose-#{exchange.id}")
    view |> form("#simulation-recorded-save-form", %{"name" => name}) |> render_submit()
  end

  defp saved(ctx), do: SavedRequest |> Ash.read!(actor: ctx.developer, tenant: ctx.tenant.id)

  defp mocks(ctx),
    do: Test |> Ash.Query.sort(name: :asc) |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)

  test "goes from recorded traffic to a saved simulation with its mock", ctx do
    exchange = exchange(ctx)
    view = open(ctx)
    pick(view, exchange, "Create order")

    refute has_element?(view, "#simulation-requests-dialog")
    assert has_element?(view, "#simulation-send-s1", "Create order")
    assert [%{name: "Create order", direction: :forward} = saved] = saved(ctx)
    assert saved.source_exchange_id == exchange.id

    # As it was recorded, without what the transport sets, and with what would
    # make a test of it switched off.
    assert {:ok, content} = SavedRequest.content(saved)
    assert content.url == "http://shop.example.com/orders?token=#{@secret}"
    assert content.body == ~s({"n": 1})
    headers = Map.new(content.headers, &{&1.name, {&1.value, &1.enabled}})
    assert headers["Authorization"] == {@secret, true}
    assert headers["alternera-test-create"] == {"mock", false}
    refute is_map_key(headers, "Content-Length")

    click(view, "#simulation-uncovered-0-answer")
    assert has_element?(view, "#simulation-answer-#{saved.id}", "shop.example.com")
    assert has_element?(view, "#simulation-answer-#{saved.id}", "/orders")
    assert has_element?(view, "#simulation-answer-#{saved.id} pre", "1042")
    view |> form("#simulation-answer-form") |> render_submit()

    refute has_element?(view, "#simulation-answer-dialog")
    refute has_element?(view, "#simulation-uncovered-0")
    assert [%{name: "Create order (simulation)", enabled: false} = mock] = mocks(ctx)
    assert mock.host_pattern == "shop.example.com"
    assert mock.conditions |> Map.values() |> Enum.map(& &1["type"]) == ["method", "path"]
    assert has_element?(view, "#simulation-made-#{mock.id}[href^='/tests/#{mock.id}/edit']")
    refute render(view) =~ @secret

    view
    |> form("#simulation-form", %{"simulation" => %{"name" => "From traffic"}})
    |> render_submit()

    refute has_element?(view, "#simulation-made")

    assert [%{send_rows: [_row], answer_rules: [%{"mock_ids" => [id]}]}] =
             Simulation.list!(actor: ctx.developer, tenant: ctx.tenant.id)

    assert id == mock.id
  end

  test "lists each request once, and leaves out what no client sent", ctx do
    exchange(ctx)
    latest = exchange(ctx, %{status_code: 503})

    run =
      exchange(ctx, %{url: "http://run.example.com/", simulation_run_id: Ecto.UUID.generate()})

    called =
      exchange(ctx, %{url: "http://called.example.com/", parent_exchange_id: latest.id})

    old =
      exchange(ctx, %{
        url: "http://shop.example.com/stock",
        method: "GET"
      })

    view = open(ctx)
    html = open_recorded(view)
    refute html =~ @secret
    assert has_element?(view, "#simulation-recorded-#{latest.id}", "2 times")
    assert has_element?(view, "#simulation-recorded-#{latest.id}", "503")
    assert has_element?(view, "#simulation-recorded-#{old.id}", "once")
    refute has_element?(view, "#simulation-recorded-#{run.id}")
    refute has_element?(view, "#simulation-recorded-#{called.id}")

    view
    |> form("#simulation-recorded-find-form", %{"find" => "STOCK", "hours" => "24"})
    |> render_change()

    render_async(view, 5_000)
    assert has_element?(view, "#simulation-recorded-#{old.id}", "in the last 24 hours")
    refute has_element?(view, "#simulation-recorded-#{latest.id}")

    view |> form("#simulation-recorded-find-form", %{"find" => "nowhere"}) |> render_change()
    render_async(view, 5_000)
    assert has_element?(view, "#simulation-recorded-none")
  end

  test "a dialog opened again has nothing of the search before it", ctx do
    exchange(ctx)
    view = open(ctx)
    click(view, "#simulation-add-request")
    click(view, "#simulation-requests-tabs button[phx-value-tab=recorded]")
    view |> form("#simulation-recorded-find-form", %{"find" => "no-such-path"}) |> render_change()
    render_click(view, "close_dialog", %{})

    # The tab searches for itself, with what the new dialog says.
    open_recorded(view)
    assert has_element?(view, "#simulation-recorded-list li")

    # The search before may end just as the dialog is there again, not asked.
    recorded = %{state: nil, rows: []}
    dialog = %{kind: :requests, recorded: recorded}
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, dialog: dialog}}

    for late <- [{:ok, {:ok, %{rows: [%{}]}}}, {:ok, :error}, {:exit, :killed}] do
      assert {:noreply, after_it} =
               AlterneraWeb.SimulationLive.handle_async(:recorded, late, socket)

      assert after_it.assigns.dialog.recorded == recorded
    end
  end

  test "says why a request is not saved, and keeps the name typed", ctx do
    saved_request(ctx, "http://shop.example.com/", %{name: "Taken"})
    whole = exchange(ctx)
    cut = exchange(ctx, %{method: "PUT", request_is_truncated: true})

    view = open(ctx)
    pick(view, whole, "Taken")
    assert has_element?(view, "#simulation-recorded-error", "already used")
    assert has_element?(view, "#simulation-recorded-name[value=Taken]")
    render_click(view, "close_dialog")

    pick(view, cut, "Cut")
    assert has_element?(view, "#simulation-recorded-error", "Only the first part of its body")
    assert length(saved(ctx)) == 1
  end

  test "makes a mock for each path, or one for the whole host", ctx do
    order = exchange(ctx)
    stock = exchange(ctx, %{url: "http://shop.example.com/stock"})

    rows =
      for {exchange, name} <- [{order, "Order"}, {stock, "Stock"}],
          do:
            send_row(
              saved_request(ctx, exchange.url, %{
                name: name,
                method: "POST",
                source_exchange_id: exchange.id
              })
            )

    gone =
      saved_request(ctx, "http://shop.example.com/gone", %{
        name: "Gone",
        method: "POST",
        source_exchange_id: Ecto.UUID.generate()
      })

    simulation = simulation(ctx, %{send_rows: rows ++ [send_row(gone)]})

    view = open(ctx, simulation.id)
    click(view, "#simulation-uncovered-0-answer")
    assert has_element?(view, "#simulation-answer-without", "Another request")
    assert has_element?(view, "#simulation-answer-create", "Create 2 mocks")
    view |> form("#simulation-answer-form", %{"reach" => "host"}) |> render_change()
    assert has_element?(view, "#simulation-answer-create", "Create mock and add rule")
    view |> form("#simulation-answer-form", %{"reach" => "path"}) |> render_submit()

    assert ["Order (simulation)", "Stock (simulation)"] = ctx |> mocks() |> Enum.map(& &1.name)
    assert has_element?(view, "#simulation-rule-r4-conditions", "/orders")
    assert has_element?(view, "#simulation-rule-r5-conditions", "/stock")

    view = open(ctx, simulation.id)
    click(view, "#simulation-uncovered-0-answer")
    view |> form("#simulation-answer-form", %{"reach" => "host"}) |> render_submit()
    assert length(mocks(ctx)) == 3
    refute has_element?(view, "#simulation-uncovered-0")
    refute has_element?(view, "#simulation-rule-r4-conditions", "/orders")
  end

  test "says that an answer is gone, and still offers an empty rule", ctx do
    gone =
      saved_request(ctx, "http://shop.example.com/", %{source_exchange_id: Ecto.UUID.generate()})

    view = open(ctx, simulation(ctx, %{send_rows: [send_row(gone)]}).id)
    assert has_element?(view, "#simulation-uncovered-0-gone", "no longer stored")
    refute has_element?(view, "#simulation-uncovered-0-answer")

    click(view, "#simulation-uncovered-0-rule")
    refute has_element?(view, "#simulation-uncovered-0")
    assert has_element?(view, "#simulation-rule-r2-editor")
    assert has_element?(view, "#simulation-rule-r2-host", "shop.example.com")
  end

  test "offers nothing recorded with Tests turned off", ctx do
    exchange = exchange(ctx)
    saved = saved_request(ctx, exchange.url, %{source_exchange_id: exchange.id})
    simulation = simulation(ctx, %{send_rows: [send_row(saved)]})
    open_view = open(ctx, simulation.id)
    click(open_view, "#simulation-uncovered-0-answer")

    {:ok, tenant} = TenantFeatures.put(ctx.tenant, :tests, false, SystemActor.new())
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    # A dialog that was open asks again.
    if Process.alive?(open_view.pid) do
      open_view |> form("#simulation-answer-form") |> render_submit()
    end

    assert mocks(ctx) == []
  end
end
