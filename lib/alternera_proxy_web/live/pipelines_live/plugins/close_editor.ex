defmodule AlterneraProxyWeb.PipelinesLive.Plugins.CloseEditor do
  @moduledoc """
  Editor for a Close step (`AlterneraProxy.Pipelines.Constructs.Close`,
  `{:builtin, :close}`). It has no setting to edit: what it closes
  (`of`) comes with the step in Before it was added with and follows that
  step's id (`PipelinesLive.ExchangePairs`). The editor says what it
  closes and that its place in After decides which After steps run inside.

  It names its step by its plugin (`pair`'s `kind`): a Throttle gives its
  turn back here, a Circuit breaker counts the response status, a Response
  cache keeps the response. When exchanges skip to After below it (a
  Response cache's hits always, a guard's refusals with `on_refusal`, from
  `pair`), it says that they land below it (`ExchangePairs.close_lands/2`).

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
    kind = kind(assigns[:pair])

    assigns =
      assign(assigns,
        of: of(assigns[:settings]),
        lands: lands(assigns[:pair]),
        opener: ExchangePairs.opener_name(kind),
        does: kind && ExchangePairs.close_does(kind)
      )

    ~H"""
    <div
      id={"#{@prefix}-close"}
      data-step-editor="close"
      class="text-sm text-gray-600 dark:text-gray-300 space-y-1"
    >
      <p>
        Closes <span class="font-mono">{@of || "?"}</span>, the {@opener || "opening"} step in Before
        it was added with<span :if={@does}>: here it {@does}</span>.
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

  defp kind(%{} = pair), do: Map.get(pair, :kind)
  defp kind(_pair), do: nil

  # Where the exchanges its step skips to After land, when it does.
  defp lands(%{} = pair),
    do: ExchangePairs.close_lands(Map.get(pair, :kind), Map.get(pair, :on_refusal))

  defp lands(_pair), do: nil
end
