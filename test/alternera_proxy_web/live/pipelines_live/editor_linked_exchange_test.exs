defmodule AlterneraProxyWeb.PipelinesLive.EditorLinkedExchangeTest do
  @moduledoc """
  The pipeline editor's Linked Exchange box, as the Mock/Spy editor's: a
  pasted exchange id linked with Update once it names an exchange the user
  can read in the tenant, the last match linked with Link to last match,
  the link removed with Clear. The editor's state changes at once (the
  preview selector follows); Save writes `source_exchange_id`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp exchange(tenant, path) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://linked.example.test#{path}",
      status_code: 200,
      client_ip: "127.0.0.1",
      request_headers: %{},
      response_headers: %{},
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Linked #{System.unique_integer([:positive])}",
          host_pattern: "linked.example.test",
          priority: 100,
          enabled: true
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp execution(tenant, pipeline, exchange, seconds_ago) do
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)

    Repo.insert_all("pipeline_executions", [
      %{
        id: Ecto.UUID.dump!(UUIDv7.from_datetime(at)),
        tenant_id: Ecto.UUID.dump!(tenant.id),
        pipeline_id: Ecto.UUID.dump!(pipeline.id),
        exchange_id: Ecto.UUID.dump!(exchange.id),
        request_id: "req-#{System.unique_integer([:positive])}",
        method: "GET",
        original_url: exchange.url,
        transformed_url: exchange.url,
        conditions_matched: true,
        summary: %{},
        execution_time_us: 100,
        success: true,
        inserted_at: DateTime.to_naive(at)
      }
    ])
  end

  defp edit(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp paste_and_update(view, exchange_id) do
    view |> element("#exchange_id_input") |> render_change(%{"exchange_id" => exchange_id})
    view |> element("#pipeline-linked-exchange-update") |> render_click()
  end

  defp save(view) do
    view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})
  end

  defp stored_link(pipeline) do
    Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: pipeline.tenant_id).source_exchange_id
  end

  test "Update links a pasted exchange: the preview offers it, and Save writes it",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/pasted")
    pipeline = pipeline(tenant)

    view = edit(conn, pipeline)
    assert has_element?(view, "#pipeline-linked-exchange-none")
    refute has_element?(view, "#pipeline-preview")

    paste_and_update(view, linked.id)

    assert has_element?(view, "#pipeline-linked-exchange-id", linked.id)
    assert has_element?(view, "#pipeline-preview-option-source[aria-pressed='true']")
    assert has_element?(view, "#pipeline-preview-exchange", "https://linked.example.test/pasted")
    assert has_element?(view, "#pipeline-editor-activity-#{pipeline.id}-source-link")

    save(view)
    assert stored_link(pipeline) == linked.id
  end

  test "an id that is not an exchange of this tenant is refused and changes nothing",
       %{conn: conn, tenant: tenant} do
    other_tenant = create_tenant(%{name: "O#{System.unique_integer([:positive])}"})
    elsewhere = exchange(other_tenant, "/elsewhere")
    linked = exchange(tenant, "/kept")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})

    view = edit(conn, pipeline)

    paste_and_update(view, elsewhere.id)
    assert_push_event(view, "notification", %{type: "error", message: message})
    assert message =~ "No exchange with id #{elsewhere.id}"
    assert has_element?(view, "#pipeline-linked-exchange-id", linked.id)

    paste_and_update(view, "not-an-id")

    assert_push_event(view, "notification", %{
      type: "error",
      message: "not-an-id is not an exchange id"
    })

    assert has_element?(view, "#pipeline-linked-exchange-id", linked.id)

    save(view)
    assert stored_link(pipeline) == linked.id
  end

  test "Enter in the box links the id instead of saving the pipeline",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/entered")
    pipeline = pipeline(tenant)

    view = edit(conn, pipeline)

    # The input belongs to the box's own form, which is not inside the
    # pipeline form, so the browser's implicit submit on Enter submits that.
    assert has_element?(view, "#exchange_id_input[form='pipeline-linked-exchange-form']")
    assert has_element?(view, "form#pipeline-linked-exchange-form")
    refute has_element?(view, "#pipeline-editor-form #pipeline-linked-exchange-form")

    view
    |> element("#pipeline-linked-exchange-form")
    |> render_submit(%{"exchange_id" => " #{linked.id} "})

    assert has_element?(view, "#pipeline-linked-exchange-id", linked.id)
    assert has_element?(view, "#exchange_id_input[value='']")
    # Linked in the editor only: nothing was saved.
    assert stored_link(pipeline) == nil

    save(view)
    assert stored_link(pipeline) == linked.id
  end

  test "the update action refuses an exchange of another tenant", %{tenant: tenant} do
    other_tenant = create_tenant(%{name: "O#{System.unique_integer([:positive])}"})
    elsewhere = exchange(other_tenant, "/elsewhere")
    pipeline = pipeline(tenant)

    assert {:error, %Ash.Error.Invalid{}} =
             pipeline
             |> Ash.Changeset.for_update(:update, %{source_exchange_id: elsewhere.id},
               authorize?: false
             )
             |> Ash.update()
  end

  test "Clear removes the link: the preview no longer offers it, and Save writes it",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/cleared")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})

    view = edit(conn, pipeline)
    assert has_element?(view, "#pipeline-preview-option-source")

    view |> element("#pipeline-linked-exchange-clear") |> render_click()

    assert has_element?(view, "#pipeline-linked-exchange-none")
    refute has_element?(view, "#pipeline-preview-option-source")
    refute has_element?(view, "#pipeline-preview")

    save(view)
    assert stored_link(pipeline) == nil
  end

  test "Connect last match links the last matched exchange", %{conn: conn, tenant: tenant} do
    matched = exchange(tenant, "/matched")
    pipeline = pipeline(tenant)
    execution(tenant, pipeline, matched, 60)

    view = edit(conn, pipeline)
    assert has_element?(view, "#pipeline-preview-option-source[disabled]")

    view |> element("#pipeline-linked-exchange-last-match") |> render_click()

    assert has_element?(view, "#pipeline-linked-exchange-id", matched.id)
    # The flow keeps the preview on the choice it settled (the last match).
    assert has_element?(view, "#pipeline-preview-option-source")
    refute has_element?(view, "#pipeline-preview-option-source[disabled]")

    save(view)
    assert stored_link(pipeline) == matched.id
  end

  test "Connect last match is disabled without a match in the last day",
       %{conn: conn, tenant: tenant} do
    view = edit(conn, pipeline(tenant))

    assert has_element?(
             view,
             "#pipeline-linked-exchange-last-match[disabled][title='No match in the last day']"
           )
  end

  test "a new pipeline has the box but no Connect last match", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines/new/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-linked-exchange")
    refute has_element?(view, "#pipeline-linked-exchange-last-match")
  end
end
