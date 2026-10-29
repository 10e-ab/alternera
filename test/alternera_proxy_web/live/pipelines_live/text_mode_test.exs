defmodule AlterneraProxyWeb.PipelinesLive.Editor.TextModeTest do
  @moduledoc """
  The Text layout's suggestion task ending (`Editor.TextMode.handle_async/2`):
  a crash is answered for the request that was on its way, so the browser,
  which waits for that request, stops waiting, and the editor may ask again.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.Editor.TextMode
  alias Phoenix.LiveView.Socket
  alias Phoenix.LiveView.Utils

  defp socket(assigns) do
    %Socket{assigns: Map.merge(%{__changed__: %{}, dom_prefix: ""}, assigns)}
  end

  test "a crash answers the request on its way and frees the editor" do
    {:noreply, socket} =
      TextMode.handle_async({:exit, :boom}, socket(%{text_suggesting: {:request, 7}}))

    assert [["pipeline_text:suggestion", %{id: "pipeline-text", request: 7, error: error}]] =
             Utils.get_push_events(socket)

    assert error =~ "did not answer"
    assert socket.assigns.text_suggesting == nil
  end

  test "an answer frees the editor" do
    {:noreply, socket} =
      TextMode.handle_async({:ok, {7, {:ok, "text"}}}, socket(%{text_suggesting: {:request, 7}}))

    assert [["pipeline_text:suggestion", %{request: 7, text: "text"}]] =
             Utils.get_push_events(socket)

    assert socket.assigns.text_suggesting == nil
  end
end
