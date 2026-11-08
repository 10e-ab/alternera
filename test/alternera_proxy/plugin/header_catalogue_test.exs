defmodule AlterneraProxy.Plugin.HeaderCatalogueTest do
  @moduledoc """
  The SDK's catalogue of common headers (`Plugin.HeaderCatalogue`): every
  name once per side, sorted, described, without the framing headers, and
  its typical values found by a name in any case.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.HeaderCatalogue

  doctest HeaderCatalogue

  @framing ~w(content-length transfer-encoding connection te upgrade keep-alive)

  for side <- [:request, :response] do
    test "#{side}: each name once, sorted ignoring case, described" do
      side = unquote(side)
      names = HeaderCatalogue.names(side)
      lower = Enum.map(names, &String.downcase/1)

      assert lower == Enum.sort(lower)
      assert lower == Enum.uniq(lower)

      for header <- HeaderCatalogue.headers(side) do
        assert header.description =~ ~r/\S/, header.name
        values = Enum.map(header.values, & &1.value)
        assert values == Enum.uniq(values), header.name
        assert Enum.all?(header.values, &(&1.description =~ ~r/\S/)), header.name
      end

      assert Enum.filter(lower, &(&1 in @framing)) == []
    end
  end

  test "the request side has the common request headers and their values" do
    names = HeaderCatalogue.names(:request)

    for name <- ~w(Accept Authorization Cache-Control Content-Type User-Agent X-Request-ID) do
      assert name in names
    end

    content_types = HeaderCatalogue.values(:request, "Content-Type") |> Enum.map(& &1.value)

    for value <-
          ~w(application/json text/plain application/x-www-form-urlencoded multipart/form-data) do
      assert value in content_types
    end

    assert %{value: "Bearer ", description: _} =
             HeaderCatalogue.values(:request, "Authorization") |> hd()
  end

  test "the sides differ where the headers do" do
    assert "Set-Cookie" in HeaderCatalogue.names(:response)
    refute "Set-Cookie" in HeaderCatalogue.names(:request)
    assert "Cookie" in HeaderCatalogue.names(:request)
    refute "Cookie" in HeaderCatalogue.names(:response)

    response_cache = HeaderCatalogue.values(:response, "Cache-Control") |> Enum.map(& &1.value)
    assert "public" in response_cache
    refute "public" in (HeaderCatalogue.values(:request, "Cache-Control") |> Enum.map(& &1.value))
  end

  test "values are found ignoring case and blanks, and are empty for the unknown" do
    assert HeaderCatalogue.values(:request, "  ACCEPT ") ==
             HeaderCatalogue.values(:request, "Accept")

    assert HeaderCatalogue.values(:request, "X-Unheard-Of") == []
    assert HeaderCatalogue.values(:request, "Cookie") == []
    assert HeaderCatalogue.values(:request, nil) == []
  end
end
