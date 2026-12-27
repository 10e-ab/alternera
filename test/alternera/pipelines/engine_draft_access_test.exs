defmodule Alternera.Pipelines.EngineDraftAccessTest do
  @moduledoc """
  A call with a draft token first passes the access its environment serves
  (`Pipelines.Engine`, `live_gate/4`): the API access and the access blocks
  the same call without the token meets, and then the draft's own. The draft
  can only be stricter, and what Live refuses is refused before a step of
  the draft runs.
  """

  # async: false — clears node-wide :pipelines_cache entries.
  use Alternera.DataCase, async: false

  import Alternera.DraftTokenFixtures
  import Alternera.SpecsFixtures, only: [member: 2]
  import Alternera.TestHelpers

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Cache
  alias Alternera.Pipelines.Compiler
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Releases

  @host "orders.local"
  @staff "6f1c3c1e-0000-4000-8000-000000000001"
  @other "6f1c3c1e-0000-4000-8000-000000000002"

  setup do
    tenant = create_tenant()
    admin = member(tenant, "tenant_admin")
    on_exit(fn -> Cache.clear(tenant.id, :test) end)
    %{tenant: tenant, admin: admin}
  end

  defp live!(ctx, attrs),
    do: pipeline!(ctx.tenant, @host, [respond("live")], attrs)

  # The request with `changes` drafted per pipeline; returns its id.
  defp drafted!(ctx, changes) do
    request = request!(ctx.tenant, ctx.admin, Enum.map(changes, &elem(&1, 0)))
    for {pipeline, changed} <- changes, do: draft!(request, ctx.admin, pipeline, changed)
    Cache.clear(ctx.tenant.id, :test)
    request.id
  end

  defp token(request_id, more \\ %{}) do
    %{
      token_id: Ecto.UUID.generate(),
      token_name: "Postman",
      owner_id: nil,
      kind: if(request_id, do: :request, else: :saved),
      request_id: request_id,
      reference: nil
    }
    |> Map.merge(more)
  end

  defp call(ctx, draft, client, more \\ %{}) do
    auth = if client, do: %{client_id: client, groups: [], scopes: []}, else: %{}
    auth = if draft, do: Map.put(auth, :draft_call, draft), else: auth

    request =
      Map.merge(
        %{
          method: "GET",
          path: "/orders",
          host: @host,
          headers: %{"host" => @host},
          query_string: "",
          scheme: "http",
          port: 80,
          auth_info: auth
        },
        more
      )

    {:ok, tracked, applied} = Engine.apply_pipelines(request, ctx.tenant.id)
    {said(tracked[:pipeline_result]), applied}
  end

  defp release_all!(ctx) do
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.admin)
    {:ok, _live} = Releases.activate(ctx.tenant, release.id, ctx.admin)
  end

  # What the tenant's Live runs as its compiled module.
  defp compiled!(ctx, stored) do
    {:ok, %{module_name: module}} = Compiler.compile_pipelines(ctx.tenant.id, stored, version: 1)
    mode!(ctx, module)
  end

  defp mode!(ctx, module) do
    key = {ctx.tenant.id, :eval_mode}
    now = System.monotonic_time(:millisecond)
    :ets.insert(:pipelines_cache, {key, {{:compiled, module, 1}, now}})
    on_exit(fn -> :ets.delete(:pipelines_cache, key) end)
  end

  defp said(%{error: %{status: status}}), do: status
  defp said(%{answer: %{body: body}}), do: body
  defp said(nil), do: nil

  test "a block the draft emptied still holds, and nothing of the draft runs", ctx do
    live = live!(ctx, %{access_clients: [@staff]})
    id = drafted!(ctx, [{live, %{access_clients: [], implementation: [respond("draft")]}}])

    assert {403, _} = call(ctx, nil, @other)
    assert {403, []} = call(ctx, token(id), @other)
    assert {403, []} = call(ctx, token(id), nil)
    assert {403, []} = call(ctx, token(id, %{carried?: true}), @other)
    assert {"draft", [_]} = call(ctx, token(id), @staff)
  end

  test "a guarded pipeline the draft turns off still guards what is behind it", ctx do
    guarded = live!(ctx, %{access_clients: [@staff], priority: 10})
    _behind = live!(ctx, %{priority: 90})
    id = drafted!(ctx, [{guarded, %{enabled: false}}])

    assert {403, []} = call(ctx, token(id), @other)
    assert {"live", [_]} = call(ctx, token(id), @staff)
  end

  test "the draft's own block is asked too", ctx do
    live = live!(ctx, %{})
    id = drafted!(ctx, [{live, %{access_clients: [@staff]}}])

    assert {"live", _} = call(ctx, nil, @other)
    assert {403, [%{result: %{refused: true}}]} = call(ctx, token(id), @other)
    assert {"live", _} = call(ctx, token(id), @staff)
  end

  test "a guarded pipeline whose body condition is not decided yet is taken to match", ctx do
    guarded =
      live!(ctx, %{
        access_clients: [@staff],
        priority: 10,
        conditions: [
          %{"type" => "request_body", "operator" => "contains", "pattern" => "x"}
        ]
      })

    open =
      live!(ctx, %{
        priority: 5,
        conditions: [%{"type" => "request_body", "operator" => "contains", "pattern" => "y"}]
      })

    id = drafted!(ctx, [{guarded, %{access_clients: []}}, {open, %{enabled: false}}])
    unread = %{body_match: :assumed}
    assert {403, []} = call(ctx, token(id), @other, unread)

    # Known not to match, as on a tenant that reads no body to match: Live
    # goes past it, and so does a draft call.
    known = %{body_match: :unavailable}
    refute match?({403, _}, call(ctx, nil, @other, known))
    refute match?({403, _}, call(ctx, token(id), @other, known))
  end

  describe "a step of the draft that changes the address" do
    setup ctx do
      first = live!(ctx, %{priority: 10, implementation: [%{"id" => "go", "type" => "continue"}]})

      guarded =
        live!(ctx, %{
          priority: 50,
          access_clients: [@staff],
          conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/admin"}]
        })

      rewrite = %{
        "id" => "to-admin",
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [%{"type" => "path", "action" => "rewrite", "value" => "/admin"}]
        }
      }

      %{first: first, guarded: guarded, before: %{before: [rewrite]}}
    end

    test "is held to who Live lets in at the new one", ctx do
      open = %{access_clients: [], implementation: [respond("admin draft")]}
      id = drafted!(ctx, [{ctx.first, ctx.before}, {ctx.guarded, open}])

      assert {403, [%{result: %{refused: true}}]} = call(ctx, token(id), @other)
      assert {"admin draft", [_, _]} = call(ctx, token(id), @staff)
    end

    test "also when the draft turns the guarded pipeline off", ctx do
      id = drafted!(ctx, [{ctx.first, ctx.before}, {ctx.guarded, %{enabled: false}}])

      assert {403, [%{result: %{refused: true}}]} = call(ctx, token(id), @other)
      assert {nil, [_]} = call(ctx, token(id), @staff)
    end

    test "also when the draft sends it upstream itself, but not where Live does so", ctx do
      upstream = %{implementation: [%{"id" => "u", "type" => "upstream"}]}
      id = drafted!(ctx, [{ctx.first, Map.merge(ctx.before, upstream)}])
      assert {403, [%{result: %{refused: true}}]} = call(ctx, token(id), @other)
      assert {nil, [_]} = call(ctx, token(id), @staff)

      # Live sends it there for anyone, and a draft of another pipeline changes
      # nothing of that.
      ctx.first
      |> Ash.Changeset.for_update(:update, Map.merge(ctx.before, upstream), authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)

      id = drafted!(ctx, [{ctx.guarded, %{priority: 60}}])
      assert {nil, [_]} = call(ctx, nil, @other)
      assert {nil, [_]} = call(ctx, token(id), @other)
    end

    test "and what Live lets in is not kept with the request", ctx do
      id = drafted!(ctx, [{ctx.first, ctx.before}])
      auth = %{client_id: @staff, groups: [], scopes: [], draft_call: token(id)}
      request = %{method: "GET", path: "/orders", host: @host, headers: %{}, auth_info: auth}
      {:ok, tracked, _applied} = Engine.apply_pipelines(request, ctx.tenant.id)
      refute Map.has_key?(tracked.pipeline_state, :live_access)
    end
  end

  test "what is saved but not released opens nothing either", ctx do
    live = live!(ctx, %{access_clients: [@staff]})
    release_control!(ctx.tenant, true)
    release_all!(ctx)

    live
    |> Ash.Changeset.for_update(:update, %{access_clients: []}, authorize?: false)
    |> Ash.update!(tenant: ctx.tenant.id)

    Cache.clear(ctx.tenant.id, :test)

    assert {403, _} = call(ctx, nil, @other)
    assert {403, []} = call(ctx, token(nil), @other)
    assert {"live", _} = call(ctx, token(nil), @staff)
  end

  test "the module a compiled Live still runs is asked as well as the list", ctx do
    live = live!(ctx, %{})
    id = drafted!(ctx, [{live, %{implementation: [respond("draft")]}}])

    strict = %{
      "id" => live.id,
      "name" => live.name,
      "enabled" => true,
      "priority" => 50,
      "host_pattern" => @host,
      "conditions" => [],
      "access_clients" => [@staff],
      "implementation" => [%{"id" => "u", "type" => "upstream"}]
    }

    compiled!(ctx, [strict])

    assert {403, _} = call(ctx, nil, @other)
    assert {403, []} = call(ctx, token(id), @other)
    assert {"draft", [_]} = call(ctx, token(id), @staff)

    # An environment with no release of its own runs the same module.
    qa =
      Alternera.Testing.Environment
      |> Ash.Changeset.for_create(:create, %{name: "QA", source: :releases},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    in_qa = fn draft, client ->
      auth = %{client_id: client, groups: [], scopes: [], environment_id: qa.id}
      auth = if draft, do: Map.put(auth, :draft_call, draft), else: auth
      call(ctx, nil, nil, %{auth_info: auth})
    end

    assert {403, _} = in_qa.(nil, @other)
    assert {403, []} = in_qa.(token(id), @other)
    assert {"draft", [_]} = in_qa.(token(id), @staff)
  end

  test "a guard only the running module has holds behind an undecided body", ctx do
    open =
      live!(ctx, %{
        priority: 1,
        conditions: [%{"type" => "request_body", "operator" => "contains", "pattern" => "x"}]
      })

    behind = live!(ctx, %{priority: 2})
    id = drafted!(ctx, [{open, %{}}])

    stored = fn pipeline, more ->
      Map.merge(
        %{
          "id" => pipeline.id,
          "name" => pipeline.name,
          "enabled" => true,
          "priority" => pipeline.priority,
          "host_pattern" => @host,
          "conditions" => pipeline.conditions,
          "implementation" => [%{"id" => "u", "type" => "upstream"}]
        },
        more
      )
    end

    compiled!(ctx, [stored.(open, %{}), stored.(behind, %{"access_clients" => [@staff]})])
    unread = %{body_match: :assumed}
    assert {403, []} = call(ctx, token(id), @other, unread)
    refute match?({403, _}, call(ctx, token(id), @staff, unread))
  end

  test "a module that cannot be read leaves the list to decide, as Live does", ctx do
    live = live!(ctx, %{access_clients: [@staff]})
    id = drafted!(ctx, [{live, %{access_clients: []}}])
    mode!(ctx, Alternera.NoSuchCompiledModule)

    level = Logger.level()
    Logger.configure(level: :error)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {403, []} = call(ctx, token(id), @other)
        assert {"live", [_]} = call(ctx, token(id), @staff)
      end)

    assert log =~ "the list decides"
  end

  test "a list that cannot be read refuses the call, 503", ctx do
    live = live!(ctx, %{})
    id = drafted!(ctx, [{live, %{implementation: [respond("draft")]}}])

    # What Live runs is a revision that is gone; what is saved is there.
    release_control!(ctx.tenant, true)
    release_all!(ctx)
    live |> Ash.Changeset.for_update(:update, %{priority: 7}, authorize?: false) |> Ash.update!()

    Alternera.Repo.query!("DELETE FROM pipelines_versions WHERE version_source_id = $1", [
      Ecto.UUID.dump!(to_string(live.id))
    ])

    Engine.erase_pipelines(ctx.tenant.id)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {503, []} = call(ctx, token(id), @staff)
    end)
  end

  describe "an API that checks access" do
    setup ctx do
      {:ok, definition} =
        ApiDefinition.create(
          %{
            tenant_id: ctx.tenant.id,
            name: "Orders",
            namespace: "orders",
            hosts: [@host],
            base_path: "/",
            access_check: true,
            scope_holders: %{"orders:read" => %{"clients" => [@staff]}},
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Orders", "version" => "1"},
              "paths" => %{
                "/orders" => %{"get" => %{"security" => [%{"oauth" => ["orders:read"]}]}}
              },
              "components" => %{"securitySchemes" => %{"oauth" => %{"type" => "oauth2"}}}
            }
          },
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      %{definition: definition}
    end

    defp loosen!(ctx) do
      ctx.definition
      |> Ash.Changeset.for_update(:update, %{access_check: false},
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )
      |> Ash.update!()

      Cache.clear(ctx.tenant.id, :test)
    end

    defp release!(ctx) do
      release_control!(ctx.tenant, true)
      release_all!(ctx)
      Cache.clear(ctx.tenant.id, :test)
    end

    test "holds as released, whatever is saved: 401 and 403 as Live gives them", ctx do
      live = live!(ctx, %{})
      release!(ctx)
      loosen!(ctx)
      id = drafted!(ctx, [{live, %{implementation: [respond("draft")]}}])

      for draft <- [nil, token(id), token(nil)] do
        assert {401, []} = call(ctx, draft, nil)
        assert {403, []} = call(ctx, draft, @other)
      end

      assert {"draft", _} = call(ctx, token(id), @staff)
    end

    test "Live's grant does not make the draft's block step aside once the draft drops the API",
         ctx do
      live = live!(ctx, %{access_clients: [@other]})
      release!(ctx)
      loosen!(ctx)
      id = drafted!(ctx, [{live, %{}}])

      # Live the API decides; in the draft its block does.
      assert {"live", _} = call(ctx, nil, @staff)
      assert {403, [%{result: %{refused: true}}]} = call(ctx, token(id), @staff)
    end

    test "Live's grant is for the call as it arrived, not where a draft's step sends it", ctx do
      first = live!(ctx, %{priority: 10, implementation: [%{"id" => "go", "type" => "continue"}]})

      guarded =
        live!(ctx, %{
          access_clients: [@other],
          conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/admin"}]
        })

      rewrite = %{
        "id" => "to-admin",
        "plugin" => "rewrite",
        "settings" => %{
          "rewrites" => [%{"type" => "path", "action" => "rewrite", "value" => "/admin"}]
        }
      }

      id = drafted!(ctx, [{first, %{before: [rewrite]}}, {guarded, %{access_clients: []}}])
      assert {403, [%{result: %{refused: true}}]} = call(ctx, token(id), @staff)
    end

    test "both sides grant: the block steps aside on both", ctx do
      live = live!(ctx, %{access_clients: [@other]})
      id = drafted!(ctx, [{live, %{implementation: [respond("draft")]}}])
      assert {"draft", _} = call(ctx, token(id), @staff)
    end
  end
end
