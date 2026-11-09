defmodule AlterneraProxyWeb.SafeParamsTest do
  @moduledoc """
  `URI.encode_query/1` raises on list and map values, and both shapes come
  straight out of Plug's query parsing: `methods[]=GET` decodes to a list,
  `filters[url]=x` to a nested map. Every page that rebuilds its own URI from
  the params it was given goes through here.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.SafeParams

  doctest AlterneraProxyWeb.SafeParams

  describe "encode_query/1" do
    test "flattens list values into repeated key[] pairs" do
      assert SafeParams.encode_query(%{"methods" => ["GET", "POST"]}) ==
               "methods%5B%5D=GET&methods%5B%5D=POST"
    end

    test "flattens a nested map into key[sub] pairs" do
      encoded = SafeParams.encode_query(%{"filters" => %{"url" => "example.com"}})

      assert URI.decode_query(encoded) == %{"filters[url]" => "example.com"}
    end

    test "flattens a list nested inside a map" do
      encoded = SafeParams.encode_query(%{"filters" => %{"methods" => ["GET", "POST"]}})

      assert encoded |> URI.query_decoder() |> Enum.to_list() == [
               {"filters[methods][]", "GET"},
               {"filters[methods][]", "POST"}
             ]
    end

    test "leaves plain pairs alone" do
      assert SafeParams.encode_query(%{"tab" => "user"}) == "tab=user"
    end
  end
end
