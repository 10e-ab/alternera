defmodule AlterneraWeb.AccessUnreadableError do
  @moduledoc """
  Raised by a page's mount when what the signed-in user may open could not
  be read (`LiveUserAuth`, `GuestAuth`): the request ends in a 503 page.

  A failed read lets nobody in, but it must not redirect either. The user
  is still signed in, and `/sign-in` sends a signed-in user on to `/`.
  While the database stays down, a redirect to sign-in would loop between
  the two. An error page ends the request where it is; the read has
  already logged the cause.
  """

  defexception message: "What you may open could not be read. Try again in a moment.",
               plug_status: 503
end
