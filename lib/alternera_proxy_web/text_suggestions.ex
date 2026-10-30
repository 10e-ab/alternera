defmodule AlterneraProxyWeb.TextSuggestions do
  @moduledoc """
  Suggest in the Text layouts (`Assistant.Completion`): a pipeline's
  (`PipelinesLive.Editor.TextMode`) and a test's
  (`TestsLive.Editor.TextMode`). The editor component holding the text
  calls these from its event and async handlers; `opts` name its text:

    * `:id`: the `YamlText` hook element's DOM id, which every answer names;
    * `:events`: the prefix of the hook's events (`"<events>:suggestion"`);
    * `:kind`: what the text is, `:pipeline` or `:test` (the model's
      instructions, `Completion.suggest/5`);
    * `:log`: the name the log lines start with.

  The editor's assigns: `:text_ai` (whether Suggest is offered,
  `assign_ai/1`) and `:text_suggesting` (the request on its way). One runs
  at a time per editor: each is a call the tenant's or the installation's
  key pays for, so one asked for while another is on its way is answered
  at once, without calling the backend. The answer comes back through
  `start_async(:text_suggestion, …)`, which the component hands to
  `handle_async/3`.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [push_event: 3, start_async: 3]

  require Logger

  alias AlterneraProxy.Assistant.Completion

  @doc """
  Whether the editor offers suggestions (`:text_ai`), worked out once, the
  first time its text is shown: the assistant offered to the user in the
  tenant on an API backend (`Completion.available?/2`).
  """
  @spec assign_ai(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_ai(%{assigns: assigns} = socket) when not is_map_key(assigns, :text_ai),
    do:
      assign(socket, :text_ai, Completion.available?(assigns[:current_user], assigns[:tenant_id]))

  def assign_ai(socket), do: socket

  @doc """
  A suggestion for the text around the cursor (`before`, `after`), off the
  editor's process; `request` comes back with it, so the browser can drop
  an answer to a text it no longer has.
  """
  @spec suggest(Phoenix.LiveView.Socket.t(), map(), keyword()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def suggest(socket, %{"before" => before, "after" => after_text} = params, opts)
      when is_binary(before) and is_binary(after_text) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    request = Map.get(params, "request")
    log = Keyword.fetch!(opts, :log)

    cond do
      not socket.assigns[:text_ai] ->
        Logger.warning(
          "#{log}: a suggestion asked for where the assistant is not offered " <>
            "(user #{inspect(user && user.id)}, tenant #{tenant_id})"
        )

        {:noreply, push(socket, request, {:error, :not_available}, opts)}

      socket.assigns[:text_suggesting] ->
        Logger.info(
          "#{log}: a suggestion asked for while one is on its way " <>
            "(user #{inspect(user && user.id)}, tenant #{tenant_id})"
        )

        {:noreply, push(socket, request, {:error, :busy}, opts)}

      true ->
        kind = Keyword.fetch!(opts, :kind)

        {:noreply,
         socket
         |> assign(:text_suggesting, {:request, request})
         |> start_async(:text_suggestion, fn ->
           {request, Completion.suggest(user, tenant_id, before, after_text, kind)}
         end)}
    end
  end

  def suggest(socket, params, opts) do
    Logger.warning(
      "#{Keyword.fetch!(opts, :log)}: a suggestion asked for with #{inspect(params, limit: 5)}"
    )

    {:noreply, socket}
  end

  @doc """
  A suggestion's answer, to the browser. One refused as switched off (a
  switch turned off since the editor opened) takes Suggest away too; a
  crash answers the request that was on its way, so the browser, which
  waits for that one, stops waiting.
  """
  @spec handle_async(term(), Phoenix.LiveView.Socket.t(), keyword()) ::
          {:noreply, Phoenix.LiveView.Socket.t()}
  def handle_async({:ok, {request, {:error, :not_available} = result}}, socket, opts),
    do:
      {:noreply,
       socket
       |> done()
       |> assign(:text_ai, false)
       |> push(request, result, opts)}

  def handle_async({:ok, {request, result}}, socket, opts),
    do: {:noreply, socket |> done() |> push(request, result, opts)}

  def handle_async({:exit, reason}, socket, opts) do
    Logger.error(
      "#{Keyword.fetch!(opts, :log)}: the text suggestion crashed: #{inspect(reason, limit: 20)}"
    )

    request =
      case socket.assigns[:text_suggesting] do
        {:request, request} -> request
        _none -> nil
      end

    {:noreply, socket |> done() |> push(request, {:error, :crashed}, opts)}
  end

  defp done(socket), do: assign(socket, :text_suggesting, nil)

  defp push(socket, request, {:ok, text}, opts),
    do: push_event(socket, event(opts), %{id: opts[:id], request: request, text: text})

  defp push(socket, request, {:error, reason}, opts),
    do:
      push_event(socket, event(opts), %{id: opts[:id], request: request, error: message(reason)})

  defp event(opts), do: Keyword.fetch!(opts, :events) <> ":suggestion"

  defp message(:not_available),
    do: "Suggestions are switched off here, or need the assistant on an API backend."

  defp message(:busy), do: "A suggestion is still on its way."
  defp message(:no_key), do: "The assistant's API backend has no key."
  defp message(_reason), do: "No suggestion: the assistant's backend did not answer."
end
