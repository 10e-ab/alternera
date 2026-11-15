defmodule AlterneraProxyWeb.PipelinesLive.EditorResponseCacheStepTest do
  @moduledoc """
  A Response cache step that opens the rest of the exchange in Before, and
  its Close in After, in the pipeline editor's Parallel layout
  (`Plugins.ResponseCache.Editor`, `Plugins.CloseEditor`, `ExchangePairs`):
  the picker offers it among the openers, adding one brings its Close, its
  editor edits a response cache's settings and On miss into the draft and
  a save keeps them, and its Close says that hits land below it.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Editing.SessionSupervisor
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.ExchangePairs

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Cache step #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "cache_step_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Cache step #{System.unique_integer([:positive])}",
          host_pattern: "cache-step-#{tenant.id}.example.com",
          priority: 50,
          before: [
            %{
              "id" => "rc",
              "plugin" => "response_cache",
              "settings" => %{"key" => "${method} ${path}", "ttl" => 60}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [%{"id" => "rc-close", "plugin" => "close", "settings" => %{"of" => "rc"}}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, key: key}
  end

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp attribute(view, selector, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
    |> List.first()
  end

  defp ids(view, list_dom) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#pipeline-list-#{list_dom} > [data-pipeline-step]")
    |> LazyHTML.attribute("data-step-id")
  end

  defp add_step(view, plugin, list_dom) do
    key = attribute(view, "#pipeline-list-#{list_dom}", "data-node-list")

    view
    |> element("#pipeline-add-step-#{list_dom}")
    |> render_change(%{"_target" => ["add_step", key], "add_step" => %{key => plugin}})
  end

  defp set_field(view, field, value) do
    name = "#{@card}-cache-#{field}"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => value})
  end

  defp cache_settings(key) do
    key
    |> Sessions.lookup()
    |> Session.snapshot()
    |> Map.fetch!(:document)
    |> Map.fetch!("before")
    |> Enum.find(&(&1["id"] == "rc"))
    |> Map.fetch!("settings")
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

  test "Before offers it among the openers; adding one brings its Close", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    assert has_element?(
             view,
             "#pipeline-add-step-before option[value='response_cache']",
             "Response cache: the rest of the exchange"
           )

    refute has_element?(view, "#pipeline-add-step-after option[value='response_cache']")

    add_step(view, "response_cache", "before")
    assert ["rc", added] = ids(view, "before")
    assert ids(view, "after") == ["#{added}-close", "rc-close"]

    assert has_element?(
             view,
             "#pipeline-step-after-0[data-plugin='close'] #pipeline-step-after-0-pair",
             added
           )

    assert has_element?(view, "#pipeline-step-before-1 [data-step-editor='response_cache']")
    assert has_element?(view, "#pipeline-step-before-1-pair-line", "A hit skips to After")
  end

  test "its editor edits the settings and On miss into the draft, and a save keeps them",
       %{conn: conn, pipeline: pipeline, tenant: tenant, key: key} do
    view = open(conn, pipeline)

    assert has_element?(view, "##{@card}-cache-key[value='${method} ${path}']")
    assert has_element?(view, "##{@card}-cache-ttl[value='60']")
    assert has_element?(view, "##{@card}-cache-store[placeholder='its own entries']")
    assert has_element?(view, "##{@card}-cache-on_miss-run[aria-checked='true']")
    assert has_element?(view, "##{@card}-cache-on_miss-fail[aria-checked='false']")
    # On miss stands in for On failure.
    refute has_element?(view, "##{@card}-on-error")

    set_field(view, "key", "${path}")
    set_field(view, "ttl", "120")
    set_field(view, "max_entries", "500")
    set_field(view, "statuses", "200, 404")
    set_field(view, "status_header", "true")
    view |> element("##{@card}-cache-on_miss-fail") |> render_click()

    view
    |> element("##{@card}-cache-skip-lookup-add-condition")
    |> render_change(%{
      "_target" => ["node_condition_type", "skip_lookup_when"],
      "node_condition_type" => %{"skip_lookup_when" => "method"}
    })

    assert %{
             "key" => "${path}",
             "ttl" => 120,
             "limits" => %{"max_entries" => 500},
             "response" => %{"statuses" => [200, 404], "status_header" => true},
             "on_miss" => "fail",
             "skip_lookup_when" => [%{"type" => "method"}]
           } = cache_settings(key)

    assert has_element?(view, "##{@card}-cache-on_miss-fail[aria-checked='true']")
    assert has_element?(view, "##{@card}-cache-on_miss-help", "cache_miss")
    assert has_element?(view, "##{@card}-cache-condition-skip_lookup_when-0")

    # Run on, the default, takes the key out; a cleared field too.
    view |> element("##{@card}-cache-on_miss-run") |> render_click()
    set_field(view, "max_entries", "")
    settings = cache_settings(key)
    refute Map.has_key?(settings, "on_miss")
    refute Map.has_key?(settings, "limits")

    view |> element("##{@card}-cache-condition-skip_lookup_when-0-remove") |> render_click()
    refute Map.has_key?(cache_settings(key), "skip_lookup_when")

    view |> element("##{@card}-cache-on_miss-fail") |> render_click()
    save(view, pipeline)

    stored = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

    assert [
             %{
               "id" => "rc",
               "settings" => %{"key" => "${path}", "ttl" => 120, "on_miss" => "fail"}
             }
           ] =
             stored.before
  end

  test "its Close names it and says that hits land below it", %{conn: conn, pipeline: pipeline} do
    view = open(conn, pipeline)

    assert has_element?(view, "#pipeline-step-after-0-close", "Closes rc")
    assert has_element?(view, "#pipeline-step-after-0-close", "Response cache")
    assert has_element?(view, "#pipeline-step-after-0-close", "keeps the response")

    assert has_element?(
             view,
             "#pipeline-step-after-0-close-lands",
             "Hits skip to here: the steps below it run on the stored response."
           )

    assert has_element?(view, "#pipeline-step-after-0-pair-line", "keeps the response")
    assert has_element?(view, "#pipeline-step-after-0-pair-line", "Hits skip to here")
  end

  test "ExchangePairs words a response cache's Close" do
    assert ExchangePairs.close_does("response_cache") == "keeps the response"
    assert ExchangePairs.close_lands("response_cache", "fail") =~ "Hits skip to here"
    assert ExchangePairs.opener_name("response_cache") == "Response cache"
    assert ExchangePairs.opener_names() == "Throttle, Circuit breaker or Response cache"
  end
end
