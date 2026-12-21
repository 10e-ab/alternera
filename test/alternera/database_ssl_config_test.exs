defmodule Alternera.DatabaseSslConfigTest do
  @moduledoc """
  `DATABASE_SSL` and `DATABASE_SSL_CACERTFILE` in `config/runtime.exs`: TLS
  from the four repos on the main database, and from the resource packages'
  repo while it uses the same database.
  """

  # async: false — reading the prod config means changing the environment.
  use ExUnit.Case, async: false

  @prod_env %{
    "DATABASE_URL" => "ecto://u:p@db.internal/db",
    "SECRET_KEY_BASE" => String.duplicate("k", 64),
    "LIVE_VIEW_SIGNING_SALT" => "salt-salt",
    "TOKEN_SIGNING_SECRET" => String.duplicate("t", 32),
    "CLOAK_KEY" => Base.encode64(String.duplicate("c", 32))
  }

  @switches ~w(DATABASE_SSL DATABASE_SSL_CACERTFILE RESOURCE_DATABASE_URL RESOURCE_REPO_SSL
               RESOURCE_REPO_SSL_CACERTFILE)

  @repos [Alternera.Repo, Alternera.TrafficRepo, Alternera.ObanRepo, Alternera.SearchRepo]

  setup do
    names = @switches ++ Map.keys(@prod_env)
    saved = Map.new(names, &{&1, System.get_env(&1)})
    Enum.each(@switches, &System.delete_env/1)
    System.put_env(@prod_env)

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  defp prod_config, do: Config.Reader.read!("config/runtime.exs", env: :prod)

  defp ssl(config, repo) do
    app = if repo == Alternera.Resource.Repo, do: :alternera_resource_sdk, else: :alternera
    get_in(config, [app, repo, :ssl])
  end

  test "unset connects without TLS" do
    config = prod_config()
    for repo <- [Alternera.Resource.Repo | @repos], do: assert(ssl(config, repo) == nil)
  end

  test "true verifies the server against the system's CAs, keeping the rest" do
    System.put_env("DATABASE_SSL", "true")
    config = prod_config()

    for repo <- [Alternera.Resource.Repo | @repos], do: assert(ssl(config, repo) == true)
    assert get_in(config, [:alternera, Alternera.Repo, :url]) == @prod_env["DATABASE_URL"]
  end

  test "a CA file verifies the server against it" do
    System.put_env("DATABASE_SSL", "1")
    System.put_env("DATABASE_SSL_CACERTFILE", "/etc/alternera/db-ca.pem")
    config = prod_config()

    for repo <- [Alternera.Resource.Repo | @repos],
        do: assert(ssl(config, repo) == [cacertfile: "/etc/alternera/db-ca.pem"])
  end

  test "anything but true or 1 leaves it off" do
    System.put_env("DATABASE_SSL", "yes")
    assert ssl(prod_config(), Alternera.Repo) == nil
  end

  test "a resource database of its own keeps its own setting" do
    System.put_env("DATABASE_SSL", "true")
    System.put_env("RESOURCE_DATABASE_URL", "ecto://u:p@resources.internal/res")
    config = prod_config()

    assert ssl(config, Alternera.Repo) == true
    assert ssl(config, Alternera.Resource.Repo) == nil

    System.put_env("RESOURCE_REPO_SSL", "true")
    assert ssl(prod_config(), Alternera.Resource.Repo) == true
  end

  test "RESOURCE_REPO_SSL wins for the resource repo on the main database" do
    System.put_env("DATABASE_SSL", "true")
    System.put_env("RESOURCE_REPO_SSL", "1")
    System.put_env("RESOURCE_REPO_SSL_CACERTFILE", "/etc/alternera/res-ca.pem")

    assert [verify: :verify_peer, cacertfile: "/etc/alternera/res-ca.pem"] =
             ssl(prod_config(), Alternera.Resource.Repo)
  end
end
