defmodule AlterneraWeb.ReturnToTest do
  @moduledoc """
  A page opened without a session comes back after the sign-in
  (`Plugs.ReturnTo`, `AuthController.success/4`), with its query, and only
  a page of this application does.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Ecto.Query, only: [from: 2]

  alias AlterneraWeb.Plugs.ReturnTo

  @flow "/pipelines/7cc77338-c97c-490c-92d8-1ec03dd5fe0e/flow" <>
          "?request_draft=01a2bbaf-9a0a-7c1f-bcb9-0b324571f39a" <>
          "&tenant_id=27ca1d1d-ce88-48dc-bbc2-1d32e04f732a"

  setup do
    tenant = create_tenant()
    %{user: create_user(%{current_tenant_id: tenant.id})}
  end

  defp open(conn \\ build_conn(), path, accept \\ "text/html,*/*;q=0.8") do
    conn |> put_req_header("accept", accept) |> get(path)
  end

  # The form's own POST, with the cookie the browser holds.
  defp sign_in(conn, user) do
    conn
    |> recycle()
    |> post("/auth/user/password/sign_in", %{
      "user" => %{"email" => to_string(user.email), "password" => "password123"}
    })
  end

  test "the page comes back with its whole query, once", %{user: user} do
    conn = open(@flow)
    assert redirected_to(conn) == "/sign-in"

    conn = sign_in(conn, user)
    assert redirected_to(conn) == @flow
    refute get_session(conn, :return_to)
  end

  test "opening the sign-in page itself goes to the monitor", %{user: user} do
    assert "/sign-in" |> open() |> sign_in(user) |> redirected_to() == "/monitor"
  end

  test "the sign-in page and a picture keep the remembered page" do
    conn = open(@flow)
    conn = conn |> recycle() |> open("/sign-in")
    assert get_session(conn, :return_to) == @flow

    conn = conn |> recycle() |> open("/monitor", "image/avif,image/webp,*/*")
    assert redirected_to(conn) == "/sign-in"
    assert get_session(conn, :return_to) == @flow
  end

  test "a download is not remembered" do
    conn = open("/export/all")
    assert redirected_to(conn) == "/sign-in"
    refute get_session(conn, :return_to)
  end

  test "a page that says something is turned off is not remembered" do
    for path <- ["/guest/turned-off", "/turned-off/requests"] do
      conn = open(path)
      assert redirected_to(conn) == "/sign-in"
      refute get_session(conn, :return_to)
    end
  end

  test "an operator's dashboard is remembered" do
    conn = open("/admin?tab=users")
    assert get_session(conn, :return_to) == "/admin?tab=users"

    conn = open("/dev/oban/jobs?state=failed")
    assert redirected_to(conn) == "/sign-in"
    assert get_session(conn, :return_to) == "/dev/oban/jobs?state=failed"
  end

  test "an address naming another host is not remembered", %{user: user} do
    conn = %{build_conn(:get, "/monitor") | request_path: "//evil.example/monitor"}

    conn =
      conn
      |> put_req_header("accept", "text/html")
      |> put_private(:phoenix_live_view, {nil, [], %{}})
      |> init_test_session(%{})
      |> ReturnTo.call([])
      |> Phoenix.Controller.redirect(to: "/sign-in")

    refute get_session(conn, :return_to)

    # A parameter is only ever part of the address.
    conn = open("/sign-in?return_to=https://evil.example")
    assert conn |> sign_in(user) |> redirected_to() == "/monitor"
  end

  test "a backslash in the query is encoded, not a crash", %{user: user} do
    conn = open("/search?q=a\\b")
    assert conn |> sign_in(user) |> redirected_to() == "/search?q=a%5Cb"
  end

  test "an address too long for the cookie keeps its path", %{user: user} do
    conn = open("/search?q=" <> String.duplicate("a", 4000))
    assert conn |> sign_in(user) |> redirected_to() == "/search"
  end

  test "a password that must be changed first keeps the page", %{user: user} do
    set_must_change(user, true)
    conn = @flow |> open() |> sign_in(user)
    assert get_session(conn, :return_to) == @flow

    # The change itself revokes the session and asks for a new sign-in.
    set_must_change(user, false)
    conn = sign_in(conn, user)
    assert redirected_to(conn) == @flow
    refute get_session(conn, :return_to)
  end

  defp set_must_change(user, value) do
    {1, _} =
      Alternera.Repo.update_all(from(u in Alternera.Accounts.User, where: u.id == ^user.id),
        set: [must_change_password: value]
      )
  end

  test "a guest goes back to a guest page only" do
    for {remembered, target} <- [
          {"/guest/requests/1?tenant=2", "/guest/requests/1?tenant=2"},
          {"/guest?tenant=2", "/guest?tenant=2"},
          {"/guestbook", "/guest"},
          {@flow, "/guest"},
          {nil, "/guest"}
        ] do
      conn = init_test_session(build_conn(), %{return_to: remembered})
      assert ReturnTo.after_sign_in(conn, true) == target
    end
  end
end
