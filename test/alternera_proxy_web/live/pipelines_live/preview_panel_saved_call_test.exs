defmodule AlterneraProxyWeb.PipelinesLive.PreviewPanelSavedCallTest do
  @moduledoc """
  "The call as saved" (`PreviewPanel.saved_call/1`) for an External step's
  record: the Request-shaped one it saves now, and the input-and-answer one
  saved before.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.PipelinesLive.PreviewPanel

  defp rendered(record) do
    render_component(&PreviewPanel.saved_call/1, id: "call", record: record)
    |> LazyHTML.from_fragment()
  end

  defp text(html, selector), do: html |> LazyHTML.query(selector) |> LazyHTML.text()

  test "an older External record shows the operation, its input and its answer" do
    html =
      rendered(%{
        "host" => "camel-example",
        "operation" => "customer.lookup",
        "input" => %{"id" => "C-1"},
        "answer" => %{"name" => "Ada Lovelace"}
      })

    assert text(html, "#call-request") =~ "CALL camel-example customer.lookup"
    assert text(html, "#call-request-body") =~ ~s("id": "C-1")
    assert text(html, "#call-response") =~ "Response 200"
    assert text(html, "#call-response-body") =~ ~s("name": "Ada Lovelace")

    assert html
           |> LazyHTML.query(
             "#call-response-body-find[data-mode='text'][data-target-id='call-response-body']"
           )
           |> Enum.count() == 1
  end

  test "a text answer is shown as it is" do
    html =
      rendered(%{"host" => "h", "operation" => "greet", "input" => %{}, "answer" => "Hello Ada"})

    assert text(html, "#call-response-body") =~ "Hello Ada"
  end

  test "a Request-shaped record is shown as a Request step's" do
    html =
      rendered(%{
        "request" => %{
          "method" => "POST",
          "url" => "http://h/ops/x",
          "headers" => [],
          "body" => %{"text" => "{}"}
        },
        "response" => %{
          "status" => 201,
          "headers" => [["content-type", "text/plain"]],
          "body" => %{"text" => "ok"}
        }
      })

    assert text(html, "#call-request") =~ "POST http://h/ops/x"
    assert text(html, "#call-response") =~ "Response 201"
    assert text(html, "#call-response-body") =~ "ok"
  end
end
