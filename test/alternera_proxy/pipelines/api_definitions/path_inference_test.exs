defmodule AlterneraProxy.Pipelines.ApiDefinitions.PathInferenceTest do
  @moduledoc """
  Path templates inferred from recorded paths: identifier-looking segments
  and places with many values become parameters named after the segment
  before them.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ApiDefinitions.PathInference

  test "numbers, UUIDs, long hex and tokens become parameters named after the segment before" do
    uuid = "550e8400-e29b-41d4-a716-446655440000"

    assert PathInference.templates([
             "/orders/123",
             "/orders/123/line-items/9",
             "/categories/7",
             "/users/" <> uuid,
             "/blobs/0123456789abcdef0123",
             "/sessions/aB3dE5fG7hJ9kL1mN2pQ4"
           ]) == %{
             "/orders/123" => "/orders/{orderId}",
             "/orders/123/line-items/9" => "/orders/{orderId}/line-items/{lineItemId}",
             "/categories/7" => "/categories/{categoryId}",
             ("/users/" <> uuid) => "/users/{userId}",
             "/blobs/0123456789abcdef0123" => "/blobs/{blobId}",
             "/sessions/aB3dE5fG7hJ9kL1mN2pQ4" => "/sessions/{sessionId}"
           }
  end

  test "words that are not plurals keep their ending" do
    assert PathInference.templates(["/status/404", "/address/1", "/analysis/2"]) == %{
             "/status/404" => "/status/{statusId}",
             "/address/1" => "/address/{addressId}",
             "/analysis/2" => "/analysis/{analysisId}"
           }
  end

  test "a place with many values under one parent becomes a parameter" do
    names = ~w(alice bob carol dave eve frank grace heidi ivan judy)
    paths = Enum.map(names, &"/users/#{&1}/profile")
    templates = PathInference.templates(["/users/me" | paths])

    assert templates |> Map.drop(["/users/me"]) |> Map.values() |> Enum.uniq() ==
             ["/users/{userId}/profile"]

    assert templates["/users/me"] == "/users/{userId}"
  end

  test "many resources side by side stay literal" do
    resources =
      ~w(orders users products carts invoices payments shipments reviews coupons categories)

    top = PathInference.templates(Enum.map(resources, &"/#{&1}"))
    assert Enum.all?(top, fn {path, template} -> path == template end)

    # Under a prefix, a resource followed by an identifier somewhere is a
    # collection, not a value.
    paths = Enum.flat_map(resources, &["/api/v1/#{&1}", "/api/v1/#{&1}/12"])
    templates = PathInference.templates(paths)
    assert templates["/api/v1/orders"] == "/api/v1/orders"
    assert templates["/api/v1/orders/12"] == "/api/v1/orders/{orderId}"
  end

  test "leaf resources under a namespace stay literal" do
    resources =
      ~w(orders users products carts invoices payments shipments reviews coupons categories)

    for prefix <- ["/api", "/api/v1", "/rest/V2.1"] do
      templates = PathInference.templates(Enum.map(resources, &"#{prefix}/#{&1}"))
      assert Enum.all?(templates, fn {path, template} -> path == template end)
    end

    # The same values under a collection are still values.
    names = Enum.map(resources, &"/api/v1/users/#{&1}")
    assert PathInference.templates(names)["/api/v1/users/orders"] == "/api/v1/users/{userId}"
  end

  test "a few values at a place stay literal" do
    assert PathInference.templates(["/users/me", "/users/admin"]) == %{
             "/users/me" => "/users/me",
             "/users/admin" => "/users/admin"
           }
  end

  test "a parameter with no literal before it is id, a second one is numbered" do
    assert PathInference.templates(["/1/2"]) == %{"/1/2" => "/{id}/{id2}"}
  end

  test "the root and a trailing slash" do
    assert PathInference.templates(["/", "/a/b/"]) == %{"/" => "/", "/a/b/" => "/a/b"}
  end
end
