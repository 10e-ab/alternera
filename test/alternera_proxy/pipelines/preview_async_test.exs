defmodule AlterneraProxy.Pipelines.PreviewAsyncTest do
  @moduledoc """
  The preview is a dry run: an Async step (`Constructs.Async`) starts
  nothing there, and runs its steps in place, at the step, on a request of
  their own, in Before and in After alike. What they do to the message is
  dropped; their outcomes are the step's `calls`.

  async: false: the forward call is pointed at a stub that reports any
  call, and none may be made.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  defmodule ReportingCall do
    @moduledoc false
    def request(call, _opts) do
      send(List.last(Process.get(:"$callers")), {:called, call})
      {:error, "refused", "a preview made a call"}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, ReportingCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)
  end

  defp exchange do
    %{
      id: "019a0000-0000-7000-8000-000000000001",
      tenant_id: @tenant,
      method: "GET",
      url: "https://api.example.com/orders/7",
      request_headers: %{"accept" => "application/json"},
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true})
    }
  end

  # An Async whose steps mark the message they see and return the input.
  defp async(id) do
    %{
      "id" => id,
      "type" => "async",
      "settings" => %{"inputs" => [%{"name" => "order", "value" => "7"}]},
      "steps" => [
        %{
          "id" => "#{id}-mark",
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "headers", "set" => %{"x-in-run" => "${input.order}"}}]
          }
        },
        %{"id" => "#{id}-ret", "plugin" => "return", "settings" => %{"value" => "${input.order}"}}
      ]
    }
  end

  defp pipeline do
    %{
      id: "p",
      name: "orders",
      tenant_id: @tenant,
      host_pattern: "api.example.com",
      conditions: [],
      before: [async("in-before")],
      implementation: [%{"id" => "up", "type" => "upstream"}],
      after: [async("in-after")],
      on_error: []
    }
  end

  test "runs an Async's steps in place in Before and After, and starts nothing" do
    result =
      Preview.run(pipeline(), exchange(), body_transformations_enabled: true, body_cap: 1_000)

    before = Enum.find(result.request_outcomes, &(&1.id == "in-before"))
    assert %{outcome: :started, summary: %{dry_run: true, inline: true}} = before
    assert [%{id: "in-before-mark", outcome: :applied}, %{id: "in-before-ret"}] = before.calls
    refute Map.has_key?(result.request.after.headers, "x-in-run")

    later = Enum.find(result.response.outcomes, &(&1.id == "in-after"))
    assert %{outcome: :started, summary: %{dry_run: true}} = later
    assert [%{id: "in-after-mark", outcome: :applied}, %{id: "in-after-ret"}] = later.calls
    refute Map.has_key?(result.response.after.headers, "x-in-run")

    refute_received {:called, _}
  end
end
