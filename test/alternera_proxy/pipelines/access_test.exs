defmodule AlterneraProxy.Pipelines.AccessTest do
  @moduledoc """
  A pipeline's access block (`Pipelines.Access`), checked as the cascade
  enters it (`Runner.cascade_step/2`): a caller it does not allow stops on
  a 403 `forbidden` error that no On error sees, before any of the
  pipeline's steps runs and without the next pipeline running instead.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Access
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error

  @user_id "5b0c3a1e-4a3f-4c1d-9d59-2b7f6f0f1a11"
  @other_id "0e1b8f7c-2d3a-4e5f-8a9b-1c2d3e4f5a6b"

  @request %{
    method: "GET",
    host: "h",
    url: "http://h/",
    path: "/orders",
    headers: %{"accept" => "application/json"},
    id: "exch-1"
  }

  defp pipeline(id, sections, extra \\ %{}) do
    {continue, extra} = Map.pop(extra, :continue, false)
    sections = Map.put(sections, :continue, continue)

    %{id: id, name: id, tenant_id: "t", priority: 100}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: "t", pipeline_id: id, pipeline_name: id}))
    |> Map.merge(extra)
  end

  defp set(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp respond(status, body),
    do: %{
      "plugin" => "respond",
      "settings" => %{"status" => status, "body" => body, "content_type" => "text/plain"}
    }

  defp cascade(pipelines, request) do
    {request, applied} =
      Enum.reduce_while(pipelines, {request, []}, fn pipeline, {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)
        acc = {next, applied ++ [one]}
        if continue?, do: {:cont, acc}, else: {:halt, acc}
      end)

    Runner.finish_cascade(request, applied)
  end

  defp caller(proxy_user_id, groups),
    do: Map.put(@request, :auth_info, %{proxy_user_id: proxy_user_id, groups: groups})

  defp put_auth(request, fields), do: %{request | auth_info: Map.merge(request.auth_info, fields)}

  describe "allows?/2" do
    test "a pipeline without a block allows anyone, anonymous too" do
      assert Access.allows?(%{}, @request)
      assert Access.allows?(%{access_groups: [], access_proxy_users: []}, @request)
    end

    test "a block allows a caller in one of its groups or named in it" do
      by_group = %{access_groups: ["partners", "ops"]}
      by_user = %{access_proxy_users: [@user_id]}

      assert Access.allows?(by_group, caller(@other_id, ["ops"]))
      refute Access.allows?(by_group, caller(@other_id, ["billing"]))
      assert Access.allows?(by_user, caller(@user_id, []))
      refute Access.allows?(by_user, caller(@other_id, ["partners"]))
    end

    test "an anonymous caller is never allowed by a block" do
      refute Access.allows?(%{access_groups: ["partners"]}, @request)
      refute Access.allows?(%{access_groups: ["partners"]}, caller(nil, ["partners"]))
    end

    test "a block by scopes needs every scope, as well as the group when both are set" do
      scopes = %{access_scopes: ["orders:read", "orders:write"]}
      both = Map.put(scopes, :access_groups, ["partners"])
      holding = %{scopes: ["orders:write", "orders:read", "x"]}

      assert Access.allows?(scopes, put_auth(caller(@user_id, []), holding))
      refute Access.allows?(scopes, put_auth(caller(@user_id, []), %{scopes: ["orders:read"]}))
      refute Access.allows?(scopes, caller(@user_id, ["partners"]))
      assert Access.allows?(both, put_auth(caller(@user_id, ["partners"]), holding))
      refute Access.allows?(both, put_auth(caller(@user_id, ["ops"]), holding))
    end

    test "a JWT caller with no proxy user is signed in, by its token's groups and scopes" do
      jwt = %{method: :jwt, subject: "svc", proxy_user_id: nil, groups: ["ops"], scopes: ["a"]}
      request = Map.put(@request, :auth_info, jwt)

      assert Access.allows?(%{access_groups: ["ops"]}, request)
      assert Access.allows?(%{access_scopes: ["a"]}, request)
      refute Access.allows?(%{access_proxy_users: [@user_id]}, request)

      refute Access.allows?(
               %{access_scopes: ["a"]},
               Map.put(@request, :auth_info, %{scopes: ["a"]})
             )
    end

    test "reads a stored map's string keys" do
      assert Access.allows?(%{"access_groups" => ["ops"]}, caller(@user_id, ["ops"]))
      refute Access.allows?(%{"access_groups" => ["ops"]}, caller(@user_id, []))
    end
  end

  describe "the cascade" do
    setup do
      partners =
        pipeline(
          "partners",
          %{
            implementation: [respond(200, "partners")],
            on_error: [respond(200, "handled")]
          },
          %{access_groups: ["partners"]}
        )

      {:ok,
       partners: partners,
       catch_all: pipeline("catch-all", %{implementation: [respond(200, "open")]})}
    end

    test "an allowed caller runs the pipeline", ctx do
      {request, [_applied]} =
        cascade([ctx.partners, ctx.catch_all], caller(@user_id, ["partners"]))

      assert %{status: :respond, answer: %{status: 200, body: "partners"}} =
               request.pipeline_result
    end

    test "a refused caller gets 403, not the next pipeline and not On error", ctx do
      {request, [applied]} = cascade([ctx.partners, ctx.catch_all], caller(@user_id, ["ops"]))

      assert %{
               status: :error,
               refused: true,
               error: %Error{type: "forbidden", status: 403, pipeline_id: "partners"},
               fail_closed_answer: %{status: 403, body: body}
             } = request.pipeline_result

      assert body =~ "forbidden"
      assert applied.id == "partners"
      assert applied.step_outcomes == []
    end

    test "a refusal in a Continue cascade stops it there, the earlier pipeline's steps kept" do
      outer = pipeline("outer", %{on_receive: [set("x-outer", "1")]}, %{continue: true})

      inner =
        pipeline("inner", %{implementation: [respond(200, "inner")]}, %{
          access_proxy_users: [@user_id]
        })

      {request, [first, second]} = cascade([outer, inner], caller(@other_id, []))

      assert first.id == "outer"
      assert second.result.refused
      assert %{status: :error, error: %Error{type: "forbidden"}} = request.pipeline_result
    end
  end
end
