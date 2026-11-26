defmodule AlterneraProxy.Resource.UI.ActionRunner do
  @moduledoc """
  Runs a resource's declared actions for the host: asks for the action's
  input and confirmation in a dialog, runs it in the background with the
  viewer's context, and shows the outcome, its message or its error, in
  that dialog. An action with no input and no confirmation opens the
  dialog as it starts, to show it running and then its outcome. An
  action with input stays open for another run (a second conversion);
  Close ends it. The runner sends no notification of its own: a handler
  that wants one calls `AlterneraProxy.Resource.UI.notify/3`. Only an
  outcome whose dialog is gone (closed while it ran, or the host moved
  on) is said in a notification, as nothing else would show it. An
  outcome that opens something (`open:`) closes the dialog. The host mounts
  one per mounted surface and one on the generated page, with `id`, `ctx`
  (whose `resource` is the resource the actions belong to) and nothing
  else.

  Two ways in:

    * a button anywhere on the page (`AlterneraProxy.Resource.UI.Components.action_button/1`)
      sends `"run"` to it with `action` and, for a record action, `record`
      (the record's id);
    * the host sends `send_update(ActionRunner, id: …, run: {action_id, target})`
      with the target already loaded: `:resource`, `{:record, record}` or
      `{:selection, records}` (the checked rows, or every record a search
      matches).

  After a run that changed something it tells the host its records are
  stale (`AlterneraProxy.Resource.UI.records_changed/1`).
  """

  use Phoenix.LiveComponent

  require Logger

  import AlterneraProxy.UIKit

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.UI
  alias AlterneraProxy.Resource.UI.Actions
  alias AlterneraProxy.Resource.UI.Context
  alias AlterneraProxy.Resource.UI.Records

  @doc "The DOM id of the runner mounted for `ctx`: a button targets it."
  @spec dom_id(Context.t()) :: String.t()
  def dom_id(%Context{key: key}), do: "alternera-resource-actions-#{:erlang.phash2(key)}"

  @impl true
  def mount(socket) do
    {:ok, assign(socket, pending: nil, errors: %{}, values: %{}, running: nil)}
  end

  @impl true
  def update(%{run: {action_id, target}}, socket) do
    {:ok, request(socket, action_id, target)}
  end

  def update(assigns, socket) do
    socket =
      case {socket.assigns[:ctx], assigns[:ctx]} do
        # The host now shows something else (another resource, the
        # browser's Back): a dialog opened for what it showed before is
        # gone with it. A run still going finishes against its own context.
        {%Context{key: old}, %Context{key: new}} when old != new ->
          assign(socket, pending: nil, errors: %{}, values: %{})

        _same ->
          socket
      end

    {:ok, assign(socket, Map.take(assigns, [:id, :ctx]))}
  end

  @impl true
  def handle_event("run", %{"action" => action_id} = params, socket) do
    ctx = socket.assigns.ctx

    with {:ok, action} <- find(ctx, action_id),
         {:ok, target} <- target(ctx, action, params),
         :ok <- offered(action, target, ctx) do
      {:noreply, request(socket, action.id, target)}
    else
      {:error, message} ->
        UI.notify(ctx, :error, message)
        {:noreply, socket}
    end
  end

  def handle_event("submit", _params, %{assigns: %{pending: nil}} = socket) do
    # A second submit, or one that arrives after the dialog closed.
    Logger.warning("Resource action dialog: ignoring a submit with no dialog open")
    {:noreply, socket}
  end

  def handle_event("submit", _params, %{assigns: %{running: %{}}} = socket) do
    # The dialog's button is off while a run goes; a submit that still
    # arrives waits for nothing.
    Logger.warning("Resource action dialog: ignoring a submit while the action runs")
    {:noreply, socket}
  end

  def handle_event("submit", params, socket) do
    %{action: action, target: target} = socket.assigns.pending
    inputs = Actions.inputs(resource(socket), action)
    values = Map.get(params, "input", %{})

    # An Ash update on one record starts from its values, so an emptied
    # field means "clear it"; a handler gets only what the reader gave.
    clear? = match?({:record, _}, target) and is_nil(action.handler)

    case Actions.cast(inputs, values, clear: clear?) do
      {:ok, input} ->
        # What was typed stays in the dialog for another run.
        {:noreply, socket |> assign(values: values) |> start(action, target, input)}

      {:error, errors} ->
        {:noreply, assign(socket, errors: errors, values: values)}
    end
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, assign(socket, pending: nil, errors: %{}, values: %{})}
  end

  @impl true
  def handle_async(:run, {:ok, {result, requests}}, socket) do
    %{action: action, ctx: run_ctx} = socket.assigns.running
    # What the handler asked of the host while it ran, in order, under the
    # context it ran in: the host answers a notification whatever it shows
    # now, and the rest only while it still shows that context.
    Enum.each(requests, &send(self(), &1))
    unless action.read_only, do: UI.records_changed(run_ctx)

    socket =
      if result.open do
        UI.open(run_ctx, result.open)
        assign(socket, pending: nil)
      else
        socket
        |> refresh_target(action, run_ctx)
        |> outcome(run_ctx, %{
          status: result.status,
          message: result.message,
          failed: result.failed
        })
      end

    socket =
      case result.download do
        {name, data} ->
          push_event(socket, "download", %{
            filename: name,
            content: Base.encode64(IO.iodata_to_binary(data)),
            content_type: MIME.from_path(name)
          })

        nil ->
          socket
      end

    {:noreply, assign(socket, running: nil)}
  end

  def handle_async(:run, {:exit, reason}, socket) do
    %{action: action, ctx: run_ctx} = socket.assigns.running
    Logger.error("Resource action #{inspect(action.id)} crashed: #{inspect(reason)}")
    # A selection may have changed some records before the crash.
    unless action.read_only, do: UI.records_changed(run_ctx)

    socket =
      outcome(socket, run_ctx, %{status: :error, message: "#{action.label} failed", failed: []})

    {:noreply, assign(socket, running: nil)}
  end

  # A dialog left open for another run holds the records it was opened
  # on; after a write they are read again, so the next run starts from
  # what the first one stored rather than from the record before it.
  defp refresh_target(socket, %{read_only: true}, _run_ctx), do: socket

  defp refresh_target(socket, _action, run_ctx) do
    case socket.assigns do
      %{pending: %{target: target} = pending, ctx: %Context{key: key}}
      when key == run_ctx.key ->
        assign(socket, pending: %{pending | target: reread(target, run_ctx)})

      _gone ->
        socket
    end
  end

  defp reread({:record, record}, ctx) do
    case reread_one(record, ctx) do
      nil -> {:record, record}
      fresh -> {:record, fresh}
    end
  end

  defp reread({:selection, [record]}, ctx), do: {:selection, [reread_one(record, ctx) || record]}

  defp reread(target, _ctx), do: target

  # The record as stored now; nil (the one held stays) when it cannot be
  # read, such as after the action deleted it.
  defp reread_one(record, ctx) do
    case Records.get(ctx, {:id, UI.record_id(record)}) do
      {:ok, fresh} ->
        fresh

      {:error, error} ->
        Logger.warning(
          "Resource action dialog: reading record #{inspect(UI.record_id(record))} " <>
            "again failed: #{inspect(error)}"
        )

        nil
    end
  end

  # The outcome in the dialog it ran from, when that is still open for the
  # same context; else in a notification, the only place left to say it.
  defp outcome(socket, run_ctx, outcome) do
    case socket.assigns do
      %{pending: %{} = pending, ctx: %Context{key: key}} when key == run_ctx.key ->
        assign(socket, pending: Map.put(pending, :outcome, outcome))

      _gone ->
        UI.notify(
          run_ctx,
          if(outcome.status == :ok, do: :success, else: :error),
          summary(outcome)
        )

        socket
    end
  end

  defp summary(%{failed: []} = result), do: result.message

  defp summary(%{failed: failed} = result) do
    shown = failed |> Enum.take(3) |> Enum.map_join("; ", &"#{&1.key}: #{&1.message}")
    more = if length(failed) > 3, do: " (and #{length(failed) - 3} more)", else: ""
    "#{result.message}. #{shown}#{more}"
  end

  # Ask for input or confirmation first when the action wants either.
  defp request(socket, action_id, target) do
    ctx = socket.assigns.ctx

    case find(ctx, action_id) do
      {:ok, action} ->
        cond do
          not Actions.allowed?(action, ctx) ->
            UI.notify(ctx, :error, "Only a tenant administrator may run #{action.label}")
            socket

          socket.assigns.running ->
            UI.notify(ctx, :warning, "#{socket.assigns.running.action.label} is still running")
            socket

          (inputs = Actions.inputs(resource(socket), action)) != [] or action.confirm ->
            assign(socket,
              pending: %{action: action, target: target, outcome: nil},
              errors: %{},
              values: Actions.prefill(inputs, target)
            )

          true ->
            socket
            |> assign(pending: %{action: action, target: target, outcome: nil})
            |> start(action, target, %{})
        end

      {:error, message} ->
        UI.notify(ctx, :error, message)
        socket
    end
  end

  # The dialog stays, with what was typed, and shows the outcome when the
  # run is done (`outcome/3`).
  defp start(socket, action, target, input) do
    ctx = socket.assigns.ctx
    resource = resource(socket)
    pending = Map.put(socket.assigns.pending || %{action: action, target: target}, :outcome, nil)

    socket
    |> assign(pending: pending, errors: %{}, running: %{action: action, ctx: ctx})
    |> start_async(:run, fn ->
      UI.with_requests(fn -> Actions.run(resource, action, target, input, ctx) end)
    end)
  end

  defp find(%Context{resource: nil}, _id), do: {:error, "No resource here to run an action on"}

  defp find(%Context{resource: %{module: module}}, id) do
    case Enum.find(Info.ui(module).actions, &(to_string(&1.id) == to_string(id))) do
      nil ->
        Logger.warning("Resource action #{inspect(id)} is not declared on #{inspect(module)}")
        {:error, "No such action"}

      action ->
        {:ok, action}
    end
  end

  defp target(_ctx, %{on: :resource}, _params), do: {:ok, :resource}

  defp target(ctx, %{on: on, label: label}, %{"record" => id})
       when on in [:record, :selection] and id not in [nil, ""] do
    case Records.get(ctx, {:id, id}) do
      {:ok, record} when on == :record ->
        {:ok, {:record, record}}

      {:ok, record} ->
        {:ok, {:selection, [record]}}

      {:error, error} ->
        Logger.warning("Resource action #{label}: reading record #{id} failed: #{inspect(error)}")
        {:error, "#{label}: the record could not be read"}
    end
  end

  defp target(_ctx, %{label: label}, _params), do: {:error, "#{label} needs a record"}

  # A button for a record the action is not offered for (its `visible`
  # says no) is refused, as the menu would not have drawn it.
  defp offered(action, target, ctx) do
    record =
      case target do
        {:record, record} -> record
        {:selection, [record]} -> record
        _resource -> nil
      end

    # Who may run it at all is `request/3`'s check, with its own message.
    if not Actions.allowed?(action, ctx) or Actions.offered?(action, record, ctx) do
      :ok
    else
      Logger.warning("Resource action #{inspect(action.id)} is not offered for that record")
      {:error, "#{action.label} is not offered for that record"}
    end
  end

  defp resource(%Phoenix.LiveView.Socket{assigns: assigns}), do: resource(assigns)
  defp resource(%{ctx: ctx}), do: ctx.resource.module

  defp many?({:selection, [_one]}), do: false
  defp many?({:selection, _records}), do: true
  defp many?(_target), do: false

  defp target_text(:resource, _resource), do: nil
  defp target_text({:record, record}, resource), do: key(resource, record)

  defp target_text({:selection, records}, _resource),
    do: "#{length(records)} #{if length(records) == 1, do: "record", else: "records"}"

  defp key(resource, record) do
    case Info.lookup_key(resource) do
      nil -> to_string(UI.record_id(record))
      field -> to_string(Map.get(record, field))
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      case assigns.pending do
        nil ->
          assign(assigns, inputs: [], about: nil, outcome: nil, again?: false)

        %{action: action, target: target} = pending ->
          inputs = Actions.inputs(resource(assigns), action)
          outcome = Map.get(pending, :outcome)

          assign(assigns,
            inputs: inputs,
            about: target_text(target, resource(assigns)),
            outcome: outcome,
            # Run (again) is offered before any outcome, and after one only
            # to an action that asks for input and no confirmation, on the
            # resource or one record (read again, `refresh_target/3`):
            # another conversion, never a second delete or a second pass
            # over a whole selection.
            again?:
              is_nil(outcome) or
                (inputs != [] and is_nil(action.confirm) and not many?(target))
          )
      end

    ~H"""
    <div id={dom_id(@ctx)}>
      <div
        :if={@pending}
        id={dom_id(@ctx) <> "-dialog"}
        class="fixed inset-0 z-50 flex items-center justify-center bg-gray-900/50 p-4"
        role="dialog"
        aria-modal="true"
        aria-labelledby={dom_id(@ctx) <> "-title"}
        phx-window-keydown="cancel"
        phx-key="escape"
        phx-target={@myself}
      >
        <form
          id={dom_id(@ctx) <> "-form"}
          class="alternera-card w-full max-w-md p-6 space-y-4"
          phx-submit="submit"
          phx-target={@myself}
        >
          <h2
            id={dom_id(@ctx) <> "-title"}
            class="text-lg font-semibold text-gray-900 dark:text-gray-100"
          >
            {@pending.action.label}<span
              :if={@about}
              class="font-normal text-gray-500 dark:text-gray-400"
            > · {@about}</span>
          </h2>
          <p :if={@pending.action.description} class="text-sm text-gray-600 dark:text-gray-300">
            {@pending.action.description}
          </p>
          <.callout :if={@pending.action.confirm} kind={:warning} size={:sm}>
            {@pending.action.confirm}
          </.callout>
          <div :for={input <- @inputs} class="space-y-1">
            <.input_field
              id={dom_id(@ctx) <> "-input-#{input.name}"}
              input={input}
              value={Map.get(@values, to_string(input.name), input.default)}
              error={@errors[input.name]}
            />
          </div>
          <p
            :if={@running}
            id={dom_id(@ctx) <> "-running"}
            class="text-sm text-gray-600 dark:text-gray-300"
            role="status"
          >
            Running…
          </p>
          <div :if={@outcome && !@running} id={dom_id(@ctx) <> "-outcome"} role="status">
            <.callout
              kind={if(@outcome.status == :ok, do: :success, else: :error)}
              size={:sm}
            >
              <span class="whitespace-pre-line">{@outcome.message}</span>
              <ul :if={@outcome.failed != []} class="mt-1 list-disc pl-5 text-xs">
                <li :for={f <- Enum.take(@outcome.failed, 10)}>
                  <span class="font-mono">{f.key}</span>: {f.message}
                </li>
                <li :if={length(@outcome.failed) > 10}>
                  and {length(@outcome.failed) - 10} more
                </li>
              </ul>
            </.callout>
          </div>
          <div class="flex justify-end gap-2 pt-2">
            <button
              type="button"
              id={dom_id(@ctx) <> "-close"}
              class="alternera-btn alternera-btn-secondary"
              phx-click="cancel"
              phx-target={@myself}
            >
              {if(@outcome || @running, do: "Close", else: "Cancel")}
            </button>
            <button
              :if={@again?}
              type="submit"
              id={dom_id(@ctx) <> "-submit"}
              disabled={@running != nil}
              class={[
                "alternera-btn",
                if(@pending.action.confirm, do: "alternera-btn-danger", else: "alternera-btn-primary")
              ]}
            >
              {@pending.action.label}
            </button>
          </div>
        </form>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :input, :map, required: true
  attr :value, :any
  attr :error, :string, default: nil

  defp input_field(%{input: %{type: Ash.Type.Boolean}} = assigns) do
    ~H"""
    <label for={@id} class="flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200">
      <input type="hidden" name={"input[#{@input.name}]"} value="false" />
      <input
        type="checkbox"
        id={@id}
        name={"input[#{@input.name}]"}
        value="true"
        checked={@value in [true, "true"]}
        class="alternera-check"
      />
      {@input.label}
    </label>
    <.help input={@input} error={@error} />
    """
  end

  defp input_field(assigns) do
    assigns =
      assign(assigns,
        options: options(assigns.input),
        html_type: html_type(assigns.input.type)
      )

    ~H"""
    <label for={@id} class="block text-sm font-medium text-gray-700 dark:text-gray-200">
      {@input.label}<span :if={@input.required?} class="text-red-600 dark:text-red-400"> *</span>
    </label>
    <%= if @options do %>
      <select
        id={@id}
        name={"input[#{@input.name}]"}
        class={["alternera-input w-full", @error && "alternera-input-error"]}
      >
        <option :if={not @input.required?} value=""></option>
        <option :for={o <- @options} value={o} selected={to_string(@value) == to_string(o)}>
          {Actions.label(o)}
        </option>
      </select>
    <% else %>
      <input
        type={@html_type}
        id={@id}
        name={"input[#{@input.name}]"}
        value={@value && to_string(@value)}
        step={@html_type == "number" && "any"}
        class={["alternera-input w-full", @error && "alternera-input-error"]}
      />
    <% end %>
    <.help input={@input} error={@error} />
    """
  end

  attr :input, :map, required: true
  attr :error, :string, default: nil

  defp help(assigns) do
    ~H"""
    <p :if={@error} class="text-xs text-red-600 dark:text-red-400">{@error}</p>
    <p :if={@input.description && !@error} class="text-xs text-gray-500 dark:text-gray-400">
      {@input.description}
    </p>
    """
  end

  defp options(%{constraints: constraints}) do
    case Keyword.get(constraints, :one_of) do
      list when is_list(list) -> list
      _ -> nil
    end
  end

  defp html_type(type) when type in [Ash.Type.Integer, Ash.Type.Decimal, Ash.Type.Float],
    do: "number"

  defp html_type(Ash.Type.Date), do: "date"
  defp html_type(_type), do: "text"
end
