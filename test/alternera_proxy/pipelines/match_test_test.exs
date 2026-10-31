defmodule AlterneraProxy.Pipelines.MatchTestTest do
  @moduledoc """
  `Pipelines.MatchTest.run/3` runs a request built from its arguments
  through the tenant's enabled, saved pipelines (`Engine.apply_pipelines/2`)
  as the editor's match tester does, and reports the request before and
  after, the changes in words and every pipeline that matched with its
  steps' outcomes, in evaluation order. Nothing is sent.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.MatchTest
  alias AlterneraProxy.Pipelines.Pipeline

  defp header(name),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{name => "1"}}]}
    }

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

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
        implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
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
end
