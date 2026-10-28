defmodule AlterneraProxyWeb.Components.ExchangeChangesPartialBodyTest do
  @moduledoc """
  A body after the pipelines that the recording kept only in part (its host
  is not on the tenant's large-payload file storage list) is diffed by its
  start against the recorded body's, kept whole or in part, and the diff is
  marked partial: the end of such a diff marks the cuts, not a change.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.ExchangeChanges

  @before_start ~s([{"data":"x","id":1},{"data":"x","id":2})
  @after_start ~s([{"data":"x","id":1,"lt":"res"},{"data":"x")

  defp exchange(response_attrs) do
    Map.merge(
      %{
        id: "01a10000-0000-7000-8000-0000000000f2",
        tenant_id: nil,
        method: "GET",
        url: "https://big.example/list",
        request_headers: %{},
        original_request: nil,
        forwarded_url: nil,
        forwarded_host: nil,
        request_storage_type: nil,
        request_body_size: 0,
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_content_type: "application/json",
        rewritten_bodies: %{
          "response" => %{
            "size" => 73_093,
            "content_type" => "application/json",
            "storage_type" => "inline_text",
            "text" => @after_start,
            "truncated" => true
          }
        }
      },
      response_attrs
    )
  end

  test "both kept in part: their starts are diffed, marked partial" do
    exchange =
      exchange(%{
        response_storage_type: :inline_text,
        response_text_body: @before_start,
        response_body_size: 72_000,
        response_is_truncated: true
      })

    assert %{response: %{body: {:diff, body}}} = ExchangeChanges.build(exchange, [], :unmasked)

    # Each cut back to its last complete element and closed: valid JSON, so
    # the diff pairs the elements.
    assert %{
             before: ~s([{"data":"x","id":1}]),
             after: ~s([{"data":"x","id":1,"lt":"res"}]),
             partial?: true
           } = body

    assert {:ok, _} = Jason.decode(body.before)
    assert {:ok, _} = Jason.decode(body.after)
  end

  describe "complete_json_start/1" do
    test "cuts a JSON start back to its last complete element" do
      assert ExchangeChanges.complete_json_start(~s({"a":1,"b":{"c":[1,2]},"d":"x)) ==
               ~s({"a":1,"b":{"c":[1,2]}})

      # Commas and brackets inside strings, and escaped quotes, are text.
      assert ExchangeChanges.complete_json_start(~s([{"s":"a,]\\"b"},{"s":"c)) ==
               ~s([{"s":"a,]\\"b"}])
    end

    test "leaves complete JSON whole" do
      assert ExchangeChanges.complete_json_start(~s([{"a":1},{"b":2}])) == ~s([{"a":1},{"b":2}])
      assert ExchangeChanges.complete_json_start(~s({"a":1,"b":2}\n)) == ~s({"a":1,"b":2}\n)
    end

    test "leaves a start with no complete element, and anything not JSON, alone" do
      assert ExchangeChanges.complete_json_start(~s([{"data":"xxx)) == ~s([{"data":"xxx)
      assert ExchangeChanges.complete_json_start("plain, text") == "plain, text"
    end
  end

  test "the recorded body kept whole is diffed against the rewritten start" do
    exchange =
      exchange(%{
        response_storage_type: :inline_text,
        response_text_body: @before_start,
        response_body_size: byte_size(@before_start),
        response_is_truncated: false
      })

    assert %{response: %{body: {:diff, %{before: ~s([{"data":"x","id":1}]), partial?: true}}}} =
             ExchangeChanges.build(exchange, [], :unmasked)
  end

  test "the panel says the diff covers the starts only" do
    exchange =
      exchange(%{
        response_storage_type: :inline_text,
        response_text_body: @before_start,
        response_body_size: 72_000,
        response_is_truncated: true
      })

    html =
      render_component(&ExchangeChanges.changes/1,
        id: "changes",
        changes: ExchangeChanges.build(exchange, [], :unmasked)
      )

    assert html =~ "Only the start of the body after the pipelines was kept"
    refute html =~ "Not shown"
  end
end
