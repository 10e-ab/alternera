defmodule AlterneraWeb.AccessUnreadableErrorTest do
  @moduledoc """
  A failed read of what a signed-in user may open ends in an error page,
  never in a redirect to sign-in, which would send them straight back.
  """

  use ExUnit.Case, async: true

  alias AlterneraWeb.AccessUnreadableError

  test "it is answered with 503, so the request ends where it is" do
    assert Plug.Exception.status(%AccessUnreadableError{}) == 503
  end

  test "it carries the reason the read gave" do
    error = %AccessUnreadableError{message: "Your view could not be read. Try again in a moment."}
    assert Exception.message(error) =~ "Try again in a moment."
  end
end
