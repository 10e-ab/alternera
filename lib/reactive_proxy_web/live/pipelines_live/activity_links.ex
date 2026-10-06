defmodule ReactiveProxyWeb.PipelinesLive.ActivityLinks do
  @moduledoc """
  Two links from a pipeline to recorded traffic, shown in the pipeline's
  expanded details panel on /pipelines and in the editor header:

    * **Linked exchange** — for a pipeline linked to an exchange
      (`source_exchange_id`: the one it was made from, or one linked in the
      editor), a View exchange link, or "Linked exchange no longer stored"
      once retention has removed it, followed by "preview uses the copy
      from <time>" when the pipeline kept a copy of it (`copy_at`, the
      pipeline's `linked_exchange_snapshot_at`). Nothing without one.
    * **Last matched** — the newest recorded pipeline execution of this
      pipeline in the last hour, as a relative time (the absolute time in the
      viewer's timezone as its tooltip) with a View exchange link, or "No
      match in the last hour". It reads recorded executions, so a match the
      tenant does not record is not counted.

  Both are read when the component mounts on a connected socket, once per
  pipeline: the details panel renders it only for an expanded row, never for
  every list row, and a collapsed row drops it. Every read runs as the
  viewer in the tenant, so the resources' read policies decide what is
  visible.

  The last match is `PipelinesLive.LastMatch.fetch/3`.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxyWeb.PipelinesLive.LastMatch

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:loaded_key, nil)
     |> assign(:copy_at, nil)
     |> assign(:source, nil)
     |> assign(:last_match, nil)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      assign(
        socket,
        Map.take(assigns, [
          :id,
          :id_prefix,
          :pipeline_id,
          :source_exchange_id,
          :copy_at,
          :tenant_id,
          :current_user
        ])
      )

    %{pipeline_id: pipeline_id, source_exchange_id: source_id, tenant_id: tenant_id} =
      socket.assigns

    key = {pipeline_id, source_id, tenant_id}

    # A stream row is re-inserted on every toggle; the component survives it
    # and keeps what it read rather than querying again.
    if connected?(socket) and socket.assigns.loaded_key != key do
      {:ok,
       socket
       |> assign(:loaded_key, key)
       |> assign(:source, load_source(socket.assigns))
       |> assign(:last_match, load_last_match(socket.assigns))}
    else
      {:ok, socket}
    end
  end

  # nil (no source) | {:stored, id} | {:gone, id} | :error
  defp load_source(%{source_exchange_id: nil}), do: nil

  defp load_source(%{source_exchange_id: exchange_id} = assigns) do
    case exchange_state(assigns, exchange_id, "linked exchange") do
      :stored -> {:stored, exchange_id}
      :gone -> {:gone, exchange_id}
      :error -> :error
    end
  end

  # :none | {:ok, %{at: DateTime.t(), exchange_id: id | nil, exchange: state}} | :error
  defp load_last_match(%{pipeline_id: pipeline_id, tenant_id: tenant_id} = assigns) do
    case LastMatch.fetch(pipeline_id, assigns.current_user, tenant_id) do
      {:ok, match} ->
        {:ok, Map.put(match, :exchange, last_match_exchange_state(assigns, match.exchange_id))}

      other ->
        other
    end
  end

  defp last_match_exchange_state(_assigns, nil), do: :none

  defp last_match_exchange_state(assigns, exchange_id),
    do: exchange_state(assigns, exchange_id, "last matched exchange")

  # Whether the exchange is still stored, read as the viewer in the tenant.
  # Only the id is selected: this is an existence check.
  defp exchange_state(assigns, exchange_id, what) do
    HttpExchange
    |> Ash.Query.filter(id == ^exchange_id)
    |> Ash.Query.select([:id])
    |> Ash.read_one(actor: assigns.current_user, tenant: assigns.tenant_id)
    |> case do
      {:ok, nil} ->
        Logger.info(
          "The #{what} #{exchange_id} of pipeline #{assigns.pipeline_id} is no longer stored"
        )

        :gone

      {:ok, _exchange} ->
        :stored

      {:error, error} ->
        Logger.error(
          "Failed to read the #{what} #{exchange_id} of pipeline #{assigns.pipeline_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :dom_id, "#{assigns.id_prefix}-#{assigns.pipeline_id}")

    ~H"""
    <div id={@dom_id} class="space-y-1 text-sm text-gray-600 dark:text-gray-300">
      <div :if={@source} id={"#{@dom_id}-source"}>
        <%= case @source do %>
          <% {:stored, exchange_id} -> %>
            <span class="font-medium text-gray-700 dark:text-gray-300">Linked exchange</span>
            ·
            <.link
              id={"#{@dom_id}-source-link"}
              navigate={"/search?exchange_id=#{exchange_id}"}
              data-no-expand
              class="inline-flex items-center text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
            >
              View exchange <.icon name="hero-arrow-top-right-on-square" class="w-3.5 h-3.5 ml-1" />
            </.link>
          <% {:gone, _exchange_id} -> %>
            <span id={"#{@dom_id}-source-gone"}>Linked exchange no longer stored</span>
            <span :if={@copy_at} id={"#{@dom_id}-source-copy"}>
              · preview uses the copy from {LastMatch.absolute_time(@copy_at, @current_user)}
            </span>
          <% :error -> %>
            <span id={"#{@dom_id}-source-error"}>Linked exchange could not be read</span>
        <% end %>
      </div>

      <div
        :if={@last_match}
        id={"#{@dom_id}-last-match"}
        title="Based on recorded pipeline executions"
      >
        <%= case @last_match do %>
          <% {:ok, match} -> %>
            <span
              id={"#{@dom_id}-last-match-at"}
              class="font-medium text-gray-700 dark:text-gray-300"
              title={LastMatch.absolute_time(match.at, @current_user)}
            >
              Last matched {LastMatch.relative_time(match.at)}
            </span>
            <%= case match.exchange do %>
              <% :stored -> %>
                ·
                <.link
                  id={"#{@dom_id}-last-match-link"}
                  navigate={"/search?exchange_id=#{match.exchange_id}"}
                  data-no-expand
                  class="inline-flex items-center text-blue-600 hover:text-blue-800 dark:text-blue-400 dark:hover:text-blue-300"
                >
                  View exchange
                  <.icon name="hero-arrow-top-right-on-square" class="w-3.5 h-3.5 ml-1" />
                </.link>
              <% :gone -> %>
                · <span id={"#{@dom_id}-last-match-gone"}>exchange no longer stored</span>
              <% :error -> %>
                · <span id={"#{@dom_id}-last-match-error"}>exchange could not be read</span>
              <% :none -> %>
            <% end %>
          <% :none -> %>
            <span id={"#{@dom_id}-last-match-none"}>No match in the last hour</span>
          <% :error -> %>
            <span id={"#{@dom_id}-last-match-error"}>Last match could not be read</span>
        <% end %>
        <.icon
          name="hero-information-circle"
          class="w-3.5 h-3.5 ml-0.5 align-text-bottom text-gray-400 dark:text-gray-500"
        />
      </div>
    </div>
    """
  end
end
