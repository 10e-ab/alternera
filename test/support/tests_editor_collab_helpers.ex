defmodule AlterneraWeb.TestsEditorCollabHelpers do
  @moduledoc """
  The setup and helpers of the collaborative test editor tests
  (`AlterneraWeb.TestsLive.EditorCollabTest`).

  Ada and Bob are tenant admins, Tess a developer (shown the tenant's
  masked values masked), Vic a log viewer. The mock carries the masked
  response header `X-Customer-Ref: secret/0`.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest, only: [build_conn: 0]
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Draft
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.SystemActor
  alias Alternera.Testing.Test

  @secret "cust-SEKRIT-value"

  @doc "The masked header's stored value."
  def secret, do: @secret

  @doc """
  A tenant masking `x-customer-ref`, Ada, Bob, Tess and Vic signed in on
  connections of their own, and a mock whose editing session is stopped
  when the test ends. The caller puts the tenant in whichever settings
  cache its LiveViews read.
  """
  def setup_tests_editor_collab(%{conn: conn}) do
    tenant =
      create_tenant(%{
        name: "Tests collab #{System.unique_integer([:positive])}",
        mask_headers: ["x-customer-ref"]
      })

    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})
    bob = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Bob"})
    tess = MaskingFixtures.member(tenant, "developer", %{name: "Tess"})
    vic = MaskingFixtures.member(tenant, "log_viewer", %{name: "Vic"})

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Collab mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        host_pattern: "collab.example.com",
        response_headers: %{"content-type" => "application/json", "X-Customer-Ref" => @secret},
        response_text_body: ~s({"ok":true}),
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    key = Sessions.key(tenant.id, :test, mock.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    Alternera.LogLevelHelpers.raise_module_level(AlterneraWeb.TestsLive.Editor, :warning)

    {:ok,
     ada: log_in_user(conn, ada),
     bob: log_in_user(build_conn(), bob),
     bob_user: bob,
     tess: log_in_user(build_conn(), tess),
     vic: log_in_user(build_conn(), vic),
     tenant: tenant,
     mock: mock,
     key: key}
  end

  @doc """
  Opens the editor. The tests list under the editor is read on the socket
  after the first render; let it land, so the page is idle when the test
  drives the editor and a presence update forwarded to the editor is not
  overtaken by the test's next call.
  """
  def open(conn, ctx) do
    {:ok, view, _html} = live_test_editor(conn, "/tests/#{ctx.mock.id}/edit")
    render(view)
    view
  end

  @doc """
  Waits for the session to handle what it was sent, and for every participant's
  page to show what the session sent it.

  A page hands a session message to its editor with `send_update/2`, a
  second message to itself: waiting for the session alone let a test's
  `render/1` reach a page between the two, and read the value from before
  (seen under load, 2026-12-05). Once a page has answered here it has
  handled the session's message, so its `send_update` is ahead of any
  render that follows, as in `AlterneraWeb.EditorCollabHelpers.settle/1`.
  """
  def settle(ctx) do
    %{participants: participants} = :sys.get_state(Sessions.lookup(ctx.key))

    for %{pid: pid} <- Map.values(participants), is_pid(pid), do: sync_page(pid)

    :ok
  end

  # A page closed since has nothing to deliver.
  defp sync_page(pid) do
    :sys.get_state(pid)
  catch
    :exit, _reason -> :ok
  end

  @doc "The draft row."
  def draft(ctx) do
    Draft
    |> Ash.Query.for_read(:by_key, %{kind: :test, document_id: ctx.mock.id})
    |> Ash.read_one!(actor: SystemActor.new(), tenant: ctx.tenant.id)
  end

  @doc "The stored mock."
  def stored(ctx), do: Ash.get!(Test, ctx.mock.id, authorize?: false, tenant: ctx.tenant.id)

  @doc """
  Types `name` in the name field, with the `_target` a browser sends:
  without one the editor takes every posted field
  (`EditingPostedFields.take/3`), and this participant's form may still hold a
  value another participant has just changed.
  """
  def type_name(view, name) do
    view
    |> form("#p0-test-editor-form", %{"test" => %{"name" => name}})
    |> render_change(%{"_target" => ["test", "name"]})
  end

  @doc "The UI key and the editing id of the response header row named `name`."
  def header_row(view, name) do
    doc = view |> render() |> LazyHTML.from_fragment()

    [key] =
      doc
      |> LazyHTML.query(~s(input[phx-value-field="name"][value="#{name}"]))
      |> LazyHTML.attribute("phx-value-key")

    [id] =
      doc
      |> LazyHTML.query("#p0-response-header-#{key}")
      |> LazyHTML.attribute("data-editing-node")

    {key, id}
  end

  @doc "Sets a response header row's `field` as a blur does."
  def set_header(view, key, field, value) do
    view
    |> element("#p0-response-header-#{field}-#{key}")
    |> render_blur(%{"value" => value})
  end

  @doc "The draft's response header row `id`."
  def row(ctx, id), do: Enum.find(draft(ctx).document["response_headers"], &(&1["id"] == id))
end
