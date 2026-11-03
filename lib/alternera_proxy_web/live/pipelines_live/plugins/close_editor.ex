defmodule AlterneraProxyWeb.PipelinesLive.Plugins.CloseEditor do
  @moduledoc """
  Editor for a Close step (`AlterneraProxy.Plugins.Close`,
  `{:builtin, :close}`). It has no setting to edit: what it closes
  (`of`) comes with the step in Before it was added with and follows that
  step's id (`PipelinesLive.ExchangePairs`). The editor says what it
  closes and that its place in After decides which After steps run inside.

  When its step skips to After on a refusal (`on_refusal`, from `pair`),
  it says that the refused exchanges land below it.

  Assigns from the pipeline editor: `id`, `prefix`, `settings` and
  `pair` (`ExchangePairs.sections_pairs/1`); it ignores the others.
  """
  use AlterneraProxyWeb, :live_component

  alias AlterneraProxyWeb.PipelinesLive.ExchangePairs

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign(:prefix, assigns[:prefix] || socket.assigns[:prefix])}
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns, of: of(assigns[:settings]), lands: lands(assigns[:pair]))

    ~H"""
    <div
      id={"#{@prefix}-close"}
      data-step-editor="close"
      class="text-sm text-gray-600 dark:text-gray-300 space-y-1"
    >
      <p>
        Closes <span class="font-mono">{@of || "?"}</span>, the Throttle or Circuit breaker step in Before
        it was added with: a Throttle gives its turn back here, a Circuit breaker counts the response status.
      </p>
      <p :if={@lands} id={"#{@prefix}-close-lands"}>
        {@lands}
      </p>
      <p class="text-xs text-gray-500 dark:text-gray-400">
        Its place in After decides what runs inside: the After steps above it run while the step holds, those below it after.
        It has no settings; it goes with its step, and its step with it.
      </p>
    </div>
    """
  end

  defp of(%{} = settings) do
    case Map.get(settings, "of") || Map.get(settings, :of) do
      of when is_binary(of) and of != "" -> of
      _none -> nil
    end
  end

  defp of(_settings), do: nil

  # Where the exchanges its step refuses land, when it skips to After.
  defp lands(%{} = pair),
    do: ExchangePairs.close_lands(Map.get(pair, :kind), Map.get(pair, :on_refusal))

  defp lands(_pair), do: nil
end
