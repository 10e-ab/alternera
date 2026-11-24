defmodule AlterneraProxyWeb.Components.SavePipelineTest do
  @moduledoc """
  **Save as pipeline test** on a recorded exchange (spec 067 FR-012,
  FR-013): the item of `HttpExchangeComponents.actions_dropdown/1` (the
  monitor's HTTP tab, its trace modal and Search) and the button in the
  editor's preview header.

  `start/5` checks the role (tenant admin or test admin, as for a mock),
  reads the pipelines the exchange executed
  (`PipelineTestFromExchange.owner_choices/1`, innermost first, then the
  pipelines a step called, `call_choices/3`, whose tests are call tests) and saves
  at once when there is one. With several it assigns
  `:pipeline_test_owner_choice`, which `owner_choice_modal/1` renders: the
  pipelines by name, the innermost (the endpoint) preselected. `choose/5`
  saves with the one picked, `cancel/1` closes the dialog.

  `save/6` calls `PipelineTests.save_from_exchange/4`. A saved test is
  announced with a flash naming the pipeline and, unless `link: false`
  (the editor, which is already on it), a link to the test in its flow
  (`?pipeline_test=`); a refusal
  with an error flash carrying the backend's message. Every refusal is
  logged.

  The caller passes the user and the tenant id: the monitor keeps the
  tenant in `tenant_id`, Search in `current_tenant_id`. A pipeline
  execution's **Save as test** saves through `save/6` too
  (`Live.Hooks.SaveExecutionTestHook`), its owner the execution's pipeline.
  """

  use Phoenix.Component
  use AlterneraProxyWeb, :verified_routes

  require Ash.Query
  require Logger

  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_modal: 1]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Testing.PipelineTestFromExchange
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.TestWriteAccess

  @assign :pipeline_test_owner_choice

  @doc "The assign `owner_choice_modal/1` reads: nil, or the open choice."
  def assign_name, do: @assign

  @doc """
  The menu item was picked on exchange `exchange_id`. `source` names the
  page for the log.
  """
  @spec start(Phoenix.LiveView.Socket.t(), String.t(), term(), String.t() | nil, String.t()) ::
          Phoenix.LiveView.Socket.t()
  def start(socket, exchange_id, user, tenant_id, source) do
    with :granted <- access(user, tenant_id, source),
         {:ok, exchange} <- load(exchange_id, user, tenant_id, source) do
      # The pipelines a step called come after those that matched: a test
      # of one of them is a call test.
      case PipelineTestFromExchange.owner_choices(exchange) ++
             PipelineTestFromExchange.call_choices(exchange, user, tenant_id) do
        [] ->
          Logger.warning(
            "#{source}: Save as pipeline test refused on #{exchange_id}: no pipeline applied"
          )

          NotificationHelpers.notify_error(
            socket,
            "No pipeline applied to this exchange, so there is nothing to test"
          )

        [owner_id] ->
          save(socket, exchange_id, owner_id, user, tenant_id, source: source)

        owner_ids ->
          choice = %{
            exchange_id: exchange_id,
            options: names(owner_ids, tenant_id),
            selected: hd(owner_ids)
          }

          assign(socket, @assign, choice)
      end
    else
      {:refused, message} -> NotificationHelpers.notify_error(socket, message)
    end
  end

  @doc """
  The dialog's Save: `params` carries `owner_id`, which must be one the
  dialog offered.
  """
  def choose(socket, params, user, tenant_id, source) do
    choice = socket.assigns[@assign]
    owner_id = params["owner_id"]

    cond do
      is_nil(choice) ->
        Logger.warning("#{source}: a pipeline test owner was chosen with no dialog open")
        socket

      owner_id in Enum.map(choice.options, & &1.id) ->
        socket
        |> assign(@assign, nil)
        |> save(choice.exchange_id, owner_id, user, tenant_id, source: source)

      true ->
        Logger.warning(
          "#{source}: #{inspect(owner_id)} is not a pipeline exchange #{choice.exchange_id} executed"
        )

        NotificationHelpers.notify_error(socket, "Choose one of the pipelines listed")
    end
  end

  @doc "Closes the owner dialog."
  def cancel(socket), do: assign(socket, @assign, nil)

  @doc """
  Saves the test of `owner_id` from `exchange_id` and says so. Options:
  `:source` (for the log), `:link` (default true: the flash links to the
  pipeline's editor). Returns `{socket, {:ok, test} | {:error, message}}`
  with `return: :result`, else the socket.
  """
  def save(socket, exchange_id, owner_id, user, tenant_id, opts \\ []) do
    source = Keyword.get(opts, :source, "SavePipelineTest")

    {socket, result} =
      case access(user, tenant_id, source) do
        :granted ->
          case PipelineTests.save_from_exchange(exchange_id, owner_id, user, tenant_id) do
            {:ok, test} ->
              {saved(socket, test, owner_id, tenant_id, Keyword.get(opts, :link, true)),
               {:ok, test}}

            {:error, message} ->
              Logger.warning(
                "#{source}: could not save a pipeline test of #{owner_id} from exchange " <>
                  "#{exchange_id}: #{message}"
              )

              {NotificationHelpers.notify_error(socket, message), {:error, message}}
          end

        {:refused, message} ->
          {NotificationHelpers.notify_error(socket, message), {:error, message}}
      end

    if Keyword.get(opts, :return) == :result, do: {socket, result}, else: socket
  end

  defp saved(socket, test, owner_id, tenant_id, link?) do
    name = owner_id |> List.wrap() |> names(tenant_id) |> hd() |> Map.fetch!(:name)
    note = PipelineTestFromExchange.cut_note(test)
    message = "Saved test \"#{test.name}\" of pipeline #{name}"
    message = if note, do: message <> ". " <> note, else: message
    type = if note, do: "warning", else: "success"

    payload =
      if link?,
        do: %{
          type: type,
          message: message,
          link:
            FlowComponents.flow_path(to_string(owner_id), nil,
              tab: :tests,
              test: to_string(test.id),
              tenant_id: tenant_id
            ),
          link_text: "Open the test",
          duration: if(note, do: 30_000, else: 10_000)
        },
        else: %{type: type, message: message}

    socket
    |> Phoenix.LiveView.put_flash(if(note, do: :warning, else: :info), message)
    |> Phoenix.LiveView.push_event("notification", payload)
  end

  defp access(user, tenant_id, source) do
    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        :granted

      access ->
        TestWriteAccess.log_refusal("#{source} create_pipeline_test", user, tenant_id, access)
        {:refused, TestWriteAccess.refusal_message(access, "create tests")}
    end
  end

  defp load(exchange_id, user, tenant_id, source) do
    with {:ok, uuid} <- cast(exchange_id, source),
         {:ok, exchange} <- Preview.load_exchange(uuid, user, tenant_id) do
      {:ok, exchange}
    else
      {:refused, _message} = refused ->
        refused

      :gone ->
        {:refused, "The exchange is no longer stored"}

      :error ->
        {:refused, "The exchange could not be read"}
    end
  end

  defp cast(exchange_id, source) do
    case Ecto.UUID.cast(exchange_id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("#{source}: #{inspect(exchange_id)} is not an exchange id")
        {:refused, "#{exchange_id} is not an exchange id"}
    end
  end

  # The pipelines by name, in the order given. One since deleted reads as
  # such: saving it is refused by the backend, which says why. When the
  # names cannot be read at all, each shows its id instead.
  defp names(ids, tenant_id) do
    {by_id, missing} =
      Pipeline
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id, :name])
      |> Ash.read(tenant: tenant_id, authorize?: false)
      |> case do
        {:ok, pipelines} ->
          {Map.new(pipelines, &{to_string(&1.id), &1.name}), fn _id -> "(deleted pipeline)" end}

        {:error, error} ->
          Logger.error(
            "SavePipelineTest: could not read the names of pipelines #{inspect(ids)}: " <>
              inspect(error)
          )

          {%{}, &"pipeline #{&1}"}
      end

    Enum.map(ids, &%{id: &1, name: Map.get_lazy(by_id, &1, fn -> missing.(&1) end)})
  end

  @doc """
  The owner dialog: one radio per pipeline the exchange executed,
  innermost first and preselected. Submits `save_pipeline_test_owner`
  (`owner_id`), cancels with `cancel_pipeline_test_owner`, both to
  `target`.
  """
  attr :choice, :map, default: nil
  attr :target, :any, default: nil

  def owner_choice_modal(assigns) do
    ~H"""
    <.alternera_modal
      :if={@choice}
      id="pipeline-test-owner-modal"
      title="Save as pipeline test"
      size="md"
      on_cancel="cancel_pipeline_test_owner"
      on_cancel_target={@target}
    >
      <:body>
        <form
          id="pipeline-test-owner-form"
          phx-submit="save_pipeline_test_owner"
          phx-target={@target}
          class="space-y-3"
        >
          <p class="text-sm text-gray-600 dark:text-gray-300">
            Several pipelines ran on this exchange. Choose the one the test belongs to; the
            innermost, the one that made the response, is listed first.
          </p>
          <fieldset class="space-y-2">
            <legend class="sr-only">Pipeline</legend>
            <label
              :for={{option, index} <- Enum.with_index(@choice.options)}
              for={"pipeline-test-owner-#{option.id}"}
              class="flex items-center gap-2 text-sm text-gray-800 dark:text-gray-200"
            >
              <input
                type="radio"
                class="alternera-radio"
                id={"pipeline-test-owner-#{option.id}"}
                name="owner_id"
                value={option.id}
                checked={option.id == @choice.selected}
              />
              <span>{option.name}</span>
              <span :if={index == 0} class="alternera-pill alternera-pill-gray">innermost</span>
            </label>
          </fieldset>
        </form>
      </:body>
      <:actions>
        <button
          type="submit"
          form="pipeline-test-owner-form"
          id="pipeline-test-owner-save"
          class="alternera-btn alternera-btn-primary"
        >
          Save test
        </button>
        <button
          type="button"
          id="pipeline-test-owner-cancel"
          phx-click="cancel_pipeline_test_owner"
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary"
        >
          Cancel
        </button>
      </:actions>
    </.alternera_modal>
    """
  end
end
