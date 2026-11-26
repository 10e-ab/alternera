defmodule AlterneraProxy.Resource.UI.Test.Harness do
  @moduledoc """
  The LiveView that plays the host in a package's UI tests: it mounts the
  component under test (`id` `"subject"`) and an action runner, does what
  the component asks the host (`put_params`, `notify`, `subscribe`, …) and
  tells the test process each request as `{:resource_ui, request}`.
  Mounted by `AlterneraProxy.Resource.UI.Test.live_ui/3`.

  Notifications are drawn in `#harness-notifications` (one `[data-kind]` element each), so
  a test can find them. A surface with `load/2`
  (`AlterneraProxy.Resource.UI.Surface`) is loaded first, as the Workbench
  loads its tab, and gets the result as `state`; `title/1` names
  `#harness-title`.
  """

  use Phoenix.LiveView

  alias AlterneraProxy.Resource.UI.ActionRunner
  alias AlterneraProxy.Resource.UI.Test.Host, as: TestHost

  @impl true
  def mount(_params, session, socket) do
    module = session["module"]
    {surface_state, title} = load(module, session["kind"], session["arg"], session["ctx"])

    {:ok,
     assign(socket,
       module: module,
       ctx: session["ctx"],
       kind: session["kind"],
       extra: Map.merge(surface_state, session["assigns"] || %{}),
       params: session["params"] || %{},
       arg: session["arg"],
       test_pid: session["test_pid"],
       toasts: [],
       title: title,
       subscriptions: %{}
     )}
  end

  # A Workbench item's `load/2` and `title/1`; a failed load raises, so the
  # test sees why.
  defp load(module, :surface, arg, ctx) do
    if function_exported?(module, :load, 2) do
      case module.load(arg, ctx) do
        {:ok, state} ->
          title = if function_exported?(module, :title, 1), do: module.title(state)
          {%{state: state}, title}

        {:error, message} ->
          raise "#{inspect(module)}.load/2 refused: #{message}"
      end
    else
      {%{}, nil}
    end
  end

  defp load(_module, _kind, _arg, _ctx), do: {%{}, nil}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="harness">
      <h1 :if={@title} id="harness-title">{@title}</h1>
      <div id="harness-notifications">
        <p :for={{kind, message} <- Enum.reverse(@toasts)} data-kind={kind}>{message}</p>
      </div>
      <%= if @kind == :surface do %>
        <.live_component
          module={@module}
          id="subject"
          prefix="subject-"
          ctx={@ctx}
          params={@params}
          arg={@arg}
          {@extra}
        />
      <% else %>
        <.live_component module={@module} id="subject" ctx={@ctx} {@extra} />
      <% end %>
      <.live_component :if={@ctx.resource} module={ActionRunner} id="runner" ctx={@ctx} />
    </div>
    """
  end

  @impl true
  def handle_info({:alternera_resource_ui, _key, request}, socket) do
    send(socket.assigns.test_pid, {:resource_ui, request})
    {:noreply, apply_request(socket, request)}
  end

  # As the proxy does: only the components that subscribed hear it.
  def handle_info({:alternera_resource_ui_broadcast, topic, message}, socket) do
    for cid <- Map.get(socket.assigns.subscriptions, topic, []),
        do: send_update(cid, message: message)

    {:noreply, socket}
  end

  defp apply_request(socket, {:put_params, params}), do: assign(socket, params: params)

  defp apply_request(socket, {:notify, kind, message}),
    do: update(socket, :toasts, &[{kind, message} | &1])

  defp apply_request(socket, {:set_title, title}), do: assign(socket, title: title)

  defp apply_request(socket, {:subscribe, topic, cid}) do
    subscriptions = socket.assigns.subscriptions

    if not Map.has_key?(subscriptions, topic) and
         AlterneraProxy.Resource.UI.Host.impl() == TestHost,
       do: TestHost.join(topic)

    recipients = subscriptions |> Map.get(topic, MapSet.new()) |> MapSet.put(cid)
    assign(socket, subscriptions: Map.put(subscriptions, topic, recipients))
  end

  defp apply_request(socket, _request), do: socket
end
