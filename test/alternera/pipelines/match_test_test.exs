defmodule Alternera.Pipelines.MatchTestTest do
  @moduledoc """
  `Pipelines.MatchTest.run/3` runs a request built from its arguments
  through the tenant's enabled, saved pipelines (`Engine.apply_pipelines/2`)
  as the editor's match tester does, and reports the request before and
  after, the changes in words and every pipeline that matched with its
  steps' outcomes, in evaluation order. Nothing is sent.
  """
  use Alternera.DataCase, async: true

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.MatchTest
  alias Alternera.Pipelines.Pipeline

  defp header(name),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{name => "1"}}]}
    }

  setup do
    tenant = Alternera.TestHelpers.create_tenant()

    create = fn name, priority, attrs ->
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: name,
            host_pattern: "shop.example.test",
            priority: priority,
            enabled: true,
            continue: true
          },
          attrs
        )
        |> PipelineFactory.to_flow()
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    first = create.("first", 10, %{on_receive: [header("X-First")]})
    second = create.("second", 20, %{on_receive: [header("X-Second")]})
    _elsewhere = create.("elsewhere", 5, %{host_pattern: "other.example.test"})

    {:ok, tenant: tenant, first: first, second: second}
  end

  test "every matching pipeline in order, with its steps, and the changes",
       %{tenant: tenant, first: first, second: second} do
    assert {:ok, result} =
             MatchTest.run(tenant.id, %{method: "GET", url: "https://shop.example.test/cart"})

    assert Enum.map(result.pipelines, & &1.id) == [first.id, second.id]
    assert Enum.map(result.pipelines, & &1.name) == ["first", "second"]
    assert [%{plugin: "rewrite"} | _] = hd(result.pipelines).steps

    assert result.original == %{
             method: "GET",
             url: "https://shop.example.test/cart",
             headers: %{}
           }

    assert result.transformed.headers["X-First"] == "1"
    assert result.transformed.headers["X-Second"] == "1"
    assert Enum.any?(result.changes, &(&1 =~ "Headers added"))
    assert result |> Jason.encode!() |> is_binary()
  end

  test "with pipeline_id: whether that pipeline matched", %{tenant: tenant, first: first} do
    assert {:ok, %{matched: true}} =
             MatchTest.run(tenant.id, %{method: "GET", url: "https://shop.example.test/"},
               pipeline_id: first.id
             )

    assert {:ok, %{matched: false, pipelines: []}} =
             MatchTest.run(tenant.id, %{method: "GET", url: "https://nowhere.example.test/"},
               pipeline_id: first.id
             )
  end

  test "headers are taken as given; Host from them wins over the URL's", %{tenant: tenant} do
    assert {:ok, result} =
             MatchTest.run(tenant.id, %{
               method: "GET",
               url: "https://nowhere.example.test/",
               headers: %{"Host" => "shop.example.test", "Accept" => "*/*"}
             })

    assert length(result.pipelines) == 2
    assert result.original.headers == %{"Host" => "shop.example.test", "Accept" => "*/*"}
  end

  test "a URL that is not absolute is an error, and says which URL" do
    assert {:error, %Ash.Error.Action.InvalidArgument{field: :url} = error} =
             MatchTest.run(Ecto.UUID.generate(), %{method: "GET", url: "/relative"})

    assert Exception.message(error) =~ ~s("/relative")
  end

  test "a path template pasted as the path matches its own pipeline", %{tenant: tenant} do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Part",
        host_pattern: "api.example.test",
        priority: 50,
        enabled: true,
        conditions: [%{"type" => "path", "operator" => "template", "pattern" => "/parts/{id}"}],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    assert {:ok, result} =
             MatchTest.run(
               tenant.id,
               %{method: "GET", url: "https://api.example.test/parts/{id}"},
               pipeline_id: pipeline.id
             )

    assert result.matched == true
    assert result.original.url == "https://api.example.test/parts/%7Bid%7D"
  end

  test "a URL already percent-encoded is left as it is", %{tenant: tenant} do
    url = "https://api.example.test/parts/a%20b?q=%7B"

    assert {:ok, %{original: %{url: ^url}}} =
             MatchTest.run(tenant.id, %{method: "GET", url: url})
  end

  describe "shown/3: what a viewer gets" do
    alias Alternera.Pipelines.ApiActions
    alias Alternera.Pipelines.Preview
    alias Alternera.Pipelines.StepVars
    alias Alternera.Pipelines.Store
    alias Alternera.Pipelines.StoreConfig
    alias Alternera.TestHelpers

    @token "live-upstream-token-7f3a"
    @request %{method: "GET", url: "https://erp.example.test/orders?api_key=k-123"}

    # The token-cache pattern: a Store step reads a store marked secret
    # into a variable, a Set step writes it to the upstream's header.
    setup %{tenant: tenant} do
      {:ok, _} =
        StoreConfig.upsert(tenant.id, "tokens", %{secret: true},
          authorize?: false,
          tenant: tenant.id
        )

      :ok = Store.put(tenant.id, {:named, "tokens"}, "erp", @token, limits: Store.Limits.new(%{}))

      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "erp",
        host_pattern: "erp.example.test",
        enabled: true,
        before: [
          %{
            "id" => "read",
            "plugin" => "store",
            "settings" => %{
              "operation" => "get",
              "store" => "tokens",
              "key" => "erp",
              "target" => %{"in" => "vars", "name" => "token"}
            }
          },
          %{
            "id" => "auth",
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "to" => %{"in" => "request_headers", "name" => "Authorization"},
                  "value" => "Bearer ${var.token}"
                }
              ]
            }
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      :ok
    end

    defp encoded(result), do: result |> Preview.external() |> Jason.encode!()

    test "run/3 alone holds the values the steps left", %{tenant: tenant} do
      assert {:ok, result} = MatchTest.run(tenant.id, @request)
      assert result.transformed.headers["Authorization"] == "Bearer " <> @token
      assert encoded(result) =~ @token
    end

    test "masked: no secret store value, no masked header or query value", %{tenant: tenant} do
      assert {:ok, result} = MatchTest.run(tenant.id, @request)
      shown = MatchTest.shown(result, tenant.id, tenant.id)

      refute encoded(shown) =~ @token
      refute encoded(shown) =~ "k-123"
      assert Map.has_key?(shown.transformed.headers, "Authorization")
      assert encoded(shown) =~ StepVars.secret_placeholder()
      # What the configuration decided is still there.
      assert [%{name: "erp", steps: [%{id: "read"}, %{id: "auth"}]}] = shown.pipelines
      assert shown.changes == result.changes
    end

    test "unmasked: the header as written, the secret store's variable still hidden",
         %{tenant: tenant} do
      assert {:ok, result} = MatchTest.run(tenant.id, @request)
      shown = MatchTest.shown(result, tenant.id, :unmasked)

      assert shown.transformed.headers["Authorization"] == "Bearer " <> @token

      for %{vars: %{"token" => value}} <- Enum.flat_map(shown.pipelines, & &1.steps),
          do: assert(value == StepVars.secret_placeholder())
    end

    test "ApiActions.match_test shows it to the actor", %{tenant: tenant} do
      for role <- [:log_viewer, :test_admin] do
        context = %{actor: TestHelpers.member_with_key(tenant, role), tenant: tenant.id}
        assert {:ok, result} = ApiActions.match_test(@request, context)
        refute Jason.encode!(result) =~ @token
        refute Jason.encode!(result) =~ "k-123"
        assert [%{name: "erp"}] = result.pipelines
      end
    end

    test "the assistant at config_only gets the outline, no value", %{tenant: tenant} do
      user = TestHelpers.create_user(%{})
      TestHelpers.create_membership(user, tenant, "tenant_admin")

      key = %{role: :tenant_admin, conversation_id: Ecto.UUID.generate()}
      actor = %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}

      assert {:ok, result} = ApiActions.match_test(@request, %{actor: actor, tenant: tenant.id})

      refute Jason.encode!(result) =~ @token
      refute Map.has_key?(result, :transformed)
      assert Enum.any?(result.changes, &(&1 =~ "Authorization"))

      assert [%{steps: [read, auth]}] = result.pipelines
      assert %{id: "read", plugin: "store"} = read
      assert %{id: "auth", plugin: "set"} = auth
      refute Map.has_key?(read, :vars)
      refute Map.has_key?(read, :summary)
    end
  end
end
