defmodule AlterneraProxyWeb.WebBindAddressTest do
  @moduledoc """
  `WEB_BIND_ADDRESS` in `config/runtime.exs`: the address of the web port in a
  release, and what `docker-compose.prod.yml` keeps on the loopback with.
  """

  # async: false — reading the prod config means changing the environment.
  use ExUnit.Case, async: false

  @prod_env %{
    "DATABASE_URL" => "ecto://u:p@127.0.0.1/db",
    "SECRET_KEY_BASE" => String.duplicate("k", 64),
    "LIVE_VIEW_SIGNING_SALT" => "salt-salt",
    "TOKEN_SIGNING_SECRET" => String.duplicate("t", 32),
    "CLOAK_KEY" => Base.encode64(String.duplicate("c", 32))
  }

  setup do
    names = ["WEB_BIND_ADDRESS" | Map.keys(@prod_env)]
    saved = Map.new(names, &{&1, System.get_env(&1)})
    System.delete_env("WEB_BIND_ADDRESS")
    System.put_env(@prod_env)

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  defp bound_ip do
    "config/runtime.exs"
    |> Config.Reader.read!(env: :prod)
    |> get_in([:alternera_proxy, AlterneraProxyWeb.Endpoint, :http, :ip])
  end

  test "unset binds every interface, as the HA example's bridge needs" do
    assert bound_ip() == {0, 0, 0, 0, 0, 0, 0, 0}
  end

  test "a literal address is bound as given" do
    System.put_env("WEB_BIND_ADDRESS", "127.0.0.1")
    assert bound_ip() == {127, 0, 0, 1}

    System.put_env("WEB_BIND_ADDRESS", "::1")
    assert bound_ip() == {0, 0, 0, 0, 0, 0, 0, 1}
  end

  test "anything else stops the boot instead of opening every interface" do
    for value <- ["", "localhost", "127.0.0.1:4000", "[::1]"] do
      System.put_env("WEB_BIND_ADDRESS", value)
      assert_raise RuntimeError, ~r/WEB_BIND_ADDRESS/, fn -> bound_ip() end
    end
  end
end
