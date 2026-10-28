defmodule AlterneraProxy.Plugins.RewriteCrashTest do
  @moduledoc """
  A rewrite that raises is the step's failure: the runner records the step
  `crashed` and its error policy decides what follows. `Transform.Head`
  used to rescue the raise and return the message unchanged, and the step
  was then recorded as applied with every rewrite listed.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Plugins.Rewrite

  @request %{
    method: "GET",
    host: "api.example.com",
    url: "http://api.example.com/",
    path: "/",
    headers: %{},
    id: "0192f0aa-0000-7000-8000-00000000e1d2"
  }

  # A prepared Rewrite step as the cache or a compiled module holds it, with a
  # `rewrite_url` whose target is not a string: `init/1` refuses such a
  # setting, so only a prepared form can carry it, and applying it raises in
  # `URI.parse/1`.
  defp crashing_rewrite(extra) do
    rewrite = %{"type" => "rewrite_url", "target_url" => 123}

    Map.merge(
      %{
        plugin: "rewrite",
        id: "rewrite-1",
        path: "on_receive/0",
        section: :on_receive,
        module: Rewrite,
        feature: nil,
        opts: %{
          direction: :request,
          rewrites: [rewrite],
          prepared: [{:other, "rewrite_url", rewrite}]
        },
        error: nil,
        skipped: [],
        contexts: %{},
        needs: [:request]
      },
      extra
    )
  end

  defp header_step do
    [step] =
      Runner.prepare(%{
        on_receive: [
          %{
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "add" => %{"X-After" => "yes"}}]
            }
          }
        ]
      }).flow.request

    %{step | path: "on_receive/1"}
  end

  defp pipeline(steps) do
    %{
      id: "00000000-0000-0000-0000-0000000000ab",
      name: "Crashing rewrite",
      tenant_id: "00000000-0000-0000-0000-000000000000",
      on_receive: steps
    }
  end

  test "a raising rewrite ends the walk as a crashed step under the fail policy" do
    result =
      Runner.run_request(pipeline([crashing_rewrite(%{policy: :fail}), header_step()]), @request)

    assert result.status == :error
    assert %Error{type: "crashed", step_id: "rewrite-1"} = result.error
    assert [%{outcome: :failed, error_type: "crashed", id: "rewrite-1"}] = result.outcomes
    # The request is as the client sent it: the rewrite did not half-apply.
    assert result.message.host == "api.example.com"
    refute Map.has_key?(result.message.headers, "X-After")
  end

  test "under continue the step is recorded crashed and the next step runs on the untouched request" do
    result =
      Runner.run_request(
        pipeline([crashing_rewrite(%{policy: :continue}), header_step()]),
        @request
      )

    assert result.status == :cont

    assert [
             %{outcome: :failed, error_type: "crashed", id: "rewrite-1"},
             %{outcome: :applied}
           ] = result.outcomes

    assert result.message.host == "api.example.com"
    assert result.message.headers["X-After"] == "yes"
  end
end
