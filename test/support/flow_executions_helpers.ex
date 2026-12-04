defmodule AlterneraWeb.FlowExecutionsHelpers do
  @moduledoc """
  The setup and helpers of the flow's Executions mode tests
  (`AlterneraWeb.PipelinesLive.FlowExecutionsTest` and
  `AlterneraWeb.PipelinesLive.FlowExecutionsRangeTest`). The tests live in
  two files so that ExUnit runs the two halves side by side: each test
  mounts the whole flow page, and one module's tests run one after another.
  """

  use AlterneraWeb, :verified_routes

  import ExUnit.Assertions, only: [flunk: 1]
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest, only: [get: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Editing.Sessions
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Repo

  @endpoint AlterneraWeb.Endpoint

  @step %{"id" => "tag", "plugin" => "rewrite", "path" => "before/0", "outcome" => "applied"}

  @doc "The step summary every recorded execution carries."
  def step, do: @step

  @doc """
  A tenant, a tenant admin signed in on `conn`, and a pipeline whose editing
  session is stopped when the test ends.
  """
  def setup_flow_executions(%{conn: conn}) do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-executions-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline = pipeline(tenant, %{})
    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline, key: key}
  end

  def pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Flow executions #{System.unique_integer([:positive])}",
          host_pattern: "flow-executions.example.test",
          priority: 100,
          enabled: true,
          before: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "set" => %{"X-Copy" => "yes"}}]
              }
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  def exchange(tenant, path \\ "/items", status \\ 200, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://flow-executions.example.test#{path}?token=secret",
          status_code: status,
          client_ip: "127.0.0.1",
          request_headers: %{"x-trace" => "abc"},
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"items":[1]}),
          response_body_size: 13,
          response_storage_type: :inline_text,
          response_content_type: "application/json",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  def record(tenant, pipeline, exchange, attrs \\ %{}) do
    url = exchange && exchange.url

    PipelineExecution
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          pipeline_id: pipeline.id,
          pipeline_revision: pipeline.revision,
          exchange_id: exchange && exchange.id,
          method: "GET",
          original_url: url || "https://flow-executions.example.test/lost",
          transformed_url: url || "https://flow-executions.example.test/lost",
          conditions_matched: true,
          summary: %{"steps" => [@step]},
          execution_time_us: 900,
          success: true
        },
        attrs
      )
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  def executions(conn, pipeline) do
    case live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions") do
      {:ok, view, _html} -> view
      other -> flunk("The flow's Executions mode did not mount: #{inspect(other)}")
    end
  end

  def pick(view, execution) do
    view |> element("#pipeline-flow-execution-pick-#{execution.id}") |> render_click()
    view
  end

  def connect(view), do: view |> element("#pipeline-flow-execution-connect") |> render_click()

  def refresh(view) do
    view |> element("#pipeline-flow-executions-refresh") |> render_click()
    view
  end

  def stored(tenant, pipeline) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline.id)
    |> Ash.Query.select([:revision, :source_exchange_id, :linked_exchange_snapshot])
    |> Ash.read_one!(tenant: tenant.id, authorize?: false)
  end

  def flow(view), do: :sys.get_state(view.pid).socket.assigns.flow

  # The traffic retention would delete: the exchange and what ran on it.
  def delete_traffic(tenant, exchange) do
    args = [Ecto.UUID.dump!(tenant.id), Ecto.UUID.dump!(exchange.id)]
    Repo.query!("DELETE FROM pipeline_executions WHERE tenant_id = $1 AND exchange_id = $2", args)
    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", args)
  end

  # A row recorded `hours` ago: its id is its time.
  def backdate(tenant, execution, hours) do
    at = DateTime.add(DateTime.utc_now(), -hours, :hour)

    Repo.query!(
      "UPDATE pipeline_executions SET id = $1 WHERE tenant_id = $2 AND id = $3",
      [
        Ecto.UUID.dump!(UUIDv7.from_datetime(at)),
        Ecto.UUID.dump!(tenant.id),
        Ecto.UUID.dump!(execution.id)
      ]
    )

    at
  end

  def query_of(view), do: view |> assert_patch() |> URI.parse() |> Map.get(:query) |> to_string()

  # A patch from the load itself comes in the join's reply, not as a message.
  def address(view), do: :sys.get_state(view.pid).socket.assigns.current_uri

  def pick_range(view, value) do
    view |> element("#pipeline-flow-executions-range") |> render_change(%{"time_range" => value})
    view
  end

  def listed(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#pipeline-flow-executions-list li[data-exchange]")
    |> Enum.count()
  end

  # The id `backdate/3` gave a row, read back.
  def listed_id(tenant, execution) do
    PipelineExecution
    |> Ash.Query.filter(exchange_id == ^execution.exchange_id)
    |> Ash.Query.filter(id >= ^UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -3, :day)))
    |> Ash.read_one!(tenant: tenant.id, authorize?: false)
    |> Map.fetch!(:id)
  end

  def connected(tenant, pipeline, exchange) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{source_exchange_id: exchange.id},
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.update!(tenant: tenant.id, authorize?: false)
  end
end
