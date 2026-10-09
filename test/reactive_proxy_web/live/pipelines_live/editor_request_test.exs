defmodule ReactiveProxyWeb.PipelinesLive.EditorRequestTest do
  @moduledoc """
  The Request step editor in the pipeline editor (`RequestEditor`): its
  fields render with the new step's defaults; the proxy-user picker lists
  only the users granted to pipelines; a URL whose origin holds a template
  is refused as it is typed; a valid step is saved as the plugin reads it;
  and the preview says what the step would call, and as whom, without
  sending anything.

  async: false: the forward side's stub is installed through the
  application env.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Proxy.HttpExchange

  defmodule StubCall do
    @moduledoc false

    # Tells the test, whose pid the env holds, that a call went out.
    def request(call, _opts) do
      send(Application.fetch_env!(:reactive_proxy, :request_editor_test_pid), {:called, call})
      {:ok, %{status: 200, headers: [], body: ~s({"ok":true}), exchange_id: nil}}
    end
  end

  setup %{conn: conn} do
    previous = Application.get_env(:reactive_proxy, :forward_call)
    Application.put_env(:reactive_proxy, :forward_call, StubCall)
    Application.put_env(:reactive_proxy, :request_editor_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:reactive_proxy, :request_editor_test_pid)

      if previous,
        do: Application.put_env(:reactive_proxy, :forward_call, previous),
        else: Application.delete_env(:reactive_proxy, :forward_call)
    end)

    tenant = create_tenant(%{name: "Request Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "request_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: create_pipeline(tenant)}
  end

  defp create_pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Main #{System.unique_integer([:positive])}",
          host_pattern: "main.example.com",
          priority: 50
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp granted(tenant, name),
    do:
      create_proxy_user(tenant, %{
        display_name: name,
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp add_step(view, plugin, list \\ "on_receive") do
    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})
  end

  defp type_into(view, name, value) do
    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  @card "pipeline-step-on_receive-0"

  test "renders its fields with the new step's defaults, and the step's Timeout", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    only = granted(tenant, "Billing bot")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_step(view, "request")

    assert has_element?(view, "##{@card} [data-step-editor='request'][data-side='request']")
    assert has_element?(view, "##{@card}-method option[value='GET'][selected]")

    for method <- ~w(POST PUT PATCH DELETE HEAD OPTIONS),
        do: assert(has_element?(view, "##{@card}-method option[value='#{method}']"))

    assert has_element?(view, "##{@card}-url[value='https://']")
    refute has_element?(view, "##{@card}-url-error")
    assert has_element?(view, "##{@card}-header-add")
    assert has_element?(view, "##{@card}-send-body")
    refute has_element?(view, "##{@card}-loc-source-in")
    assert has_element?(view, "##{@card}-loc-target-in option[value='vars'][selected]")
    assert has_element?(view, "##{@card}-loc-target-address[value='response']")
    assert has_element?(view, "##{@card}-success[value='2xx']")
    assert has_element?(view, "##{@card}-follow-redirects")
    # The only granted user is preselected.
    assert has_element?(view, "##{@card}-proxy-user option[value='#{only.id}'][selected]")

    assert has_element?(view, "##{@card}-retry-max[value='1']")
    assert has_element?(view, "##{@card}-retry-delay")
    assert has_element?(view, "##{@card}-retry-backoff option[value='exponential']")

    for kind <- ~w(5xx 4xx connection timeout unavailable tls),
        do: assert(has_element?(view, "##{@card}-retry-on-#{kind}"))

    # Request is stoppable: the step's Timeout (ms) is offered.
    assert has_element?(view, "##{@card}-timeout")
  end

  test "the proxy-user picker lists the granted users only", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    allowed = granted(tenant, "Allowed bot")
    second = granted(tenant, "Second bot")

    ungranted =
      create_proxy_user(tenant, %{
        display_name: "Not granted",
        auth_methods: [:password],
        auth_match: :any
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_step(view, "request")

    select = "##{@card}-proxy-user"
    assert has_element?(view, "#{select} option[value='#{allowed.id}']", "Allowed bot")
    assert has_element?(view, "#{select} option[value='#{second.id}']", "Second bot")
    refute has_element?(view, "#{select} option[value='#{ungranted.id}']")
    # Two granted: none is preselected.
    refute has_element?(view, "#{select} option[selected][value='#{allowed.id}']")
    refute has_element?(view, "##{@card}-no-proxy-users")
  end

  test "without a granted user, a note says how to grant one", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_step(view, "request")

    assert has_element?(view, "##{@card}-no-proxy-users", "Pipelines may act as this user")
  end

  test "a URL whose origin holds a template is refused as it is typed", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_step(view, "request")

    type_into(view, "#{@card}-url", "https://${var.host}/x")

    assert has_element?(
             view,
             "##{@card}-url-error",
             "The scheme, host and port are fixed; only the path and query take ${…}"
           )

    type_into(view, "#{@card}-url", "https://api.example.test/items/${var.id}")
    refute has_element?(view, "##{@card}-url-error")
  end

  test "saving a valid step persists its settings as the plugin reads them", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    first = granted(tenant, "A bot")
    _other = granted(tenant, "B bot")
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    add_step(view, "request")

    type_into(view, "#{@card}-method", "POST")
    type_into(view, "#{@card}-url", "https://api.example.test/translate?lang=${var.lang}")
    view |> element("##{@card}-header-add") |> render_click()
    type_into(view, "#{@card}-header-0-name", "Accept")
    type_into(view, "#{@card}-header-0-value", "application/json")
    type_into(view, "#{@card}-send-body", "true")
    assert has_element?(view, "##{@card}-loc-source-in")
    type_into(view, "#{@card}-loc-target-address", "translation")
    type_into(view, "#{@card}-proxy-user", first.id)
    type_into(view, "#{@card}-success", "2xx, 304")
    type_into(view, "#{@card}-follow-redirects", "true")
    type_into(view, "#{@card}-retry-max", "3")
    type_into(view, "#{@card}-retry-delay", "200")
    type_into(view, "#{@card}-retry-backoff", "exponential")
    type_into(view, "#{@card}-retry-on-tls", "true")
    type_into(view, "#{@card}-retry-on-timeout", "false")

    save(view, pipeline)

    assert [%{"plugin" => "request", "settings" => settings}] =
             stored(pipeline, tenant).on_receive

    assert settings == %{
             "method" => "POST",
             "url" => "https://api.example.test/translate?lang=${var.lang}",
             "headers" => [%{"name" => "Accept", "value" => "application/json"}],
             "source" => %{"in" => "request_body"},
             "target" => %{"in" => "vars", "name" => "translation"},
             "proxy_user_id" => first.id,
             "success_statuses" => ["2xx", "304"],
             "follow_redirects" => true,
             "retry" => %{
               "max_attempts" => 3,
               "delay_ms" => 200,
               "backoff" => "exponential",
               "on" => ["5xx", "connection", "tls"]
             }
           }
  end

  test "the preview says what the step would call and as whom, and sends nothing", %{
    conn: conn,
    tenant: tenant
  } do
    bot = granted(tenant, "Lookup bot")

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://shop.example.test/orders/7",
        status_code: 200,
        request_headers: %{},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"ok":true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, view, _html} =
      live(conn, "/pipelines/new?" <> URI.encode_query(from_exchange: exchange.id))

    add_step(view, "request")
    type_into(view, "#{@card}-url", "https://api.example.test/lookup")

    assert has_element?(
             view,
             "#pipeline-preview [data-would-call]",
             "would call GET https://api.example.test/lookup as Lookup bot"
           )

    refute has_element?(view, "#pipeline-preview [data-would-call]", bot.id)
    refute_received {:called, _call}
  end
end
