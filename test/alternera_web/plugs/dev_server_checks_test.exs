defmodule AlterneraWeb.Plugs.DevServerChecksTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias AlterneraWeb.Plugs.DevServerChecks

  defmodule Check do
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, :halt), do: halt(conn)
    def call(conn, name), do: assign(conn, name, true)
  end

  test "init/1 prepares the three checks, in the order Phoenix documents" do
    assert [
             {Phoenix.CodeReloader, _},
             {AshPhoenix.Plug.CheckCodegenStatus, _},
             {Phoenix.Ecto.CheckRepoStatus, repo_opts}
           ] = DevServerChecks.init(otp_app: :alternera)

    assert repo_opts[:otp_app] == :alternera
  end

  test "an ordinary request runs every check" do
    conn =
      :get
      |> conn("/")
      |> put_req_header("user-agent", "Mozilla/5.0")
      |> DevServerChecks.call([{Check, :first}, {Check, :second}])

    assert conn.assigns == %{first: true, second: true}
    assert DevServerChecks.call(conn(:get, "/"), [{Check, :first}]).assigns == %{first: true}
  end

  test "a check that halts is the last one" do
    conn = DevServerChecks.call(conn(:get, "/"), [{Check, :halt}, {Check, :second}])

    assert conn.halted
    assert conn.assigns == %{}
  end

  test "a system test's API call runs none" do
    conn =
      :get
      |> conn("/api/test/exchanges")
      |> put_req_header("user-agent", DevServerChecks.system_test_agent())
      |> DevServerChecks.call([{Check, :first}])

    assert conn.assigns == %{}
  end
end
