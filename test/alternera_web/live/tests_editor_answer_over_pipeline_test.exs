defmodule AlterneraWeb.TestsEditorAnswerOverPipelineTest do
  @moduledoc """
  The mock editor's "Also answer requests a pipeline answers itself" switch
  (`Test.answer_over_pipeline`): shown for a mock only, saved as the operator
  leaves it, off for a new mock.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDocument

  @switch "input#p0-test_answer_over_pipeline[type=checkbox][name='test[answer_over_pipeline]']"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Editor Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_test(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Test #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: ~s({"ok": true}),
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp reload(test, tenant),
    do: Ash.get!(Test, test.id, actor: Alternera.SystemActor.new(), tenant: tenant.id)

  defp find_by_name(tenant, name) do
    Test
    |> Ash.Query.filter(name == ^name)
    |> Ash.read_one!(actor: Alternera.SystemActor.new(), tenant: tenant.id)
  end

  defp submit(view, params) do
    view
    |> form("#p0-test-editor-form", test: params)
    |> render_submit()

    assert Process.alive?(view.pid)
  end

  defp mock_params(mock, answer_over_pipeline) do
    %{
      "name" => mock.name,
      "type" => "mock",
      "enabled" => "true",
      "priority" => "50",
      "status_code" => "200",
      "response_delay_ms" => "0",
      "answer_over_pipeline" => answer_over_pipeline,
      "response_text_body" => ~s({"ok": true})
    }
  end

  describe "the switch" do
    test "shows for a mock, off by default, with its label", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, @switch)
      refute has_element?(view, @switch <> "[checked]")

      assert has_element?(
               view,
               "label[for=p0-test_answer_over_pipeline]",
               "Also answer requests a pipeline answers itself"
             )

      assert has_element?(view, "#p0-test_answer_over_pipeline-help")
    end

    test "shows on for a mock stored with it on", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{answer_over_pipeline: true})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")

      assert has_element?(view, @switch <> "[checked]")
    end

    test "does not show for a spy", %{conn: conn, tenant: tenant} do
      spy = create_test(tenant, %{type: :spy})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{spy.id}/edit")

      assert has_element?(view, "#p0-test-editor-form")
      refute has_element?(view, "#p0-test_answer_over_pipeline")
    end

    test "does not show on a new spy", %{conn: conn} do
      {:ok, view, _html} = live_test_editor(conn, "/tests/new?type=spy")

      refute has_element?(view, "#p0-test_answer_over_pipeline")
    end

    test "shows on a new mock, off", %{conn: conn} do
      {:ok, view, _html} = live_test_editor(conn, "/tests/new?type=mock")

      assert has_element?(view, @switch)
      refute has_element?(view, @switch <> "[checked]")
    end
  end

  describe "saving" do
    test "switched on, the mock stores true", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      submit(view, mock_params(mock, "true"))

      assert reload(mock, tenant).answer_over_pipeline == true
    end

    test "switched off, the mock stores false", %{conn: conn, tenant: tenant} do
      mock = create_test(tenant, %{answer_over_pipeline: true})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{mock.id}/edit")
      submit(view, mock_params(mock, "false"))

      assert reload(mock, tenant).answer_over_pipeline == false
    end

    test "a new mock saved without touching it stores false", %{conn: conn, tenant: tenant} do
      name = "new mock #{System.unique_integer([:positive])}"

      {:ok, view, _html} = live_test_editor(conn, "/tests/new?type=mock")

      submit(view, %{
        "name" => name,
        "type" => "mock",
        "enabled" => "true",
        "priority" => "100",
        "status_code" => "200",
        "response_delay_ms" => "0"
      })

      assert %Test{answer_over_pipeline: false} = find_by_name(tenant, name)
    end

    test "a new mock switched on stores true", %{conn: conn, tenant: tenant} do
      name = "new mock on #{System.unique_integer([:positive])}"

      {:ok, view, _html} = live_test_editor(conn, "/tests/new?type=mock")

      submit(view, %{
        "name" => name,
        "type" => "mock",
        "enabled" => "true",
        "priority" => "100",
        "status_code" => "200",
        "response_delay_ms" => "0",
        "answer_over_pipeline" => "true"
      })

      assert %Test{answer_over_pipeline: true} = find_by_name(tenant, name)
    end

    test "saving a spy leaves it off", %{conn: conn, tenant: tenant} do
      spy = create_test(tenant, %{type: :spy})

      {:ok, view, _html} = live_test_editor(conn, "/tests/#{spy.id}/edit")
      submit(view, %{"name" => spy.name, "type" => "spy", "enabled" => "true"})

      assert reload(spy, tenant).answer_over_pipeline == false
    end
  end

  describe "the editing document" do
    test "set_field takes the switch" do
      doc = TestDocument.new(%{type: :mock})

      assert {:ok, doc, _op} =
               TestDocument.apply(doc, %{
                 "type" => "set_field",
                 "field" => "answer_over_pipeline",
                 "value" => true
               })

      assert TestDocument.to_stored(doc).answer_over_pipeline == true
    end

    test "a mock turned into a spy stores the switch off" do
      doc = TestDocument.new(%{type: :mock, answer_over_pipeline: true})

      assert {:ok, doc, _op} =
               TestDocument.apply(doc, %{
                 "type" => "set_field",
                 "field" => "type",
                 "value" => "spy"
               })

      assert TestDocument.to_stored(doc).answer_over_pipeline == false
    end
  end
end
