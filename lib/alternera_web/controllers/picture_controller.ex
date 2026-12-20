defmodule AlterneraWeb.PictureController do
  @moduledoc """
  Serves the uploaded image of a system's or a person's picture
  (`Landscape.PictureImage`) at `/pictures/systems/:id/:digest` and
  `/pictures/people/:id/:digest`.

  Session authenticated (`:browser_authenticated`). A member of the
  image's tenant (any role) sees every picture there. A guest sees the
  pictures of the systems they have a part in, their own, and those of the
  people who are not guests; another guest's photo only when the two share
  a system. Anything else is a 404, as an image that does not exist.

  The digest in the path names the version: a response is cached for a
  year, and a new upload has a new path. An image is sent with
  `x-content-type-options: nosniff` and a policy that runs nothing
  (`default-src 'none'; style-src 'unsafe-inline'; sandbox`), so an SVG
  opened on its own shows and does nothing else.
  """

  use AlterneraWeb, :controller

  require Ash.Query
  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.GuestLogins
  alias Alternera.Landscape.{Guests, Pictures, SystemRole}
  alias Alternera.SystemActor

  def show(conn, %{"owner" => owner, "id" => id} = params) when owner in ["systems", "people"] do
    user = conn.assigns.current_user
    owner = String.to_existing_atom(owner)

    with {:ok, image} <- Pictures.image(owner, id),
         true <- visible?(image, user) do
      conn
      |> put_resp_content_type(image.content_type, nil)
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_header(
        "content-security-policy",
        "default-src 'none'; style-src 'unsafe-inline'; sandbox"
      )
      |> put_resp_header("cross-origin-resource-policy", "same-origin")
      |> put_resp_header("cache-control", cache(image, params["digest"]))
      |> send_resp(200, image.data)
    else
      _none -> conn |> put_status(:not_found) |> text("No such picture.")
    end
  end

  def show(conn, _params), do: conn |> put_status(:not_found) |> text("No such picture.")

  # The digest in the path is the stored one: cache it for good.
  defp cache(%{digest: digest}, digest), do: "private, max-age=31536000, immutable"
  defp cache(_image, _digest), do: "private, no-cache"

  defp visible?(_image, %{is_super_admin: true}), do: true

  defp visible?(image, user) do
    EffectiveRole.membership?(user.id, image.tenant_id, nil) or guest_sees?(image, user)
  end

  defp guest_sees?(image, user) do
    with %{} = login <- GuestLogins.of_user_in(user.id, image.tenant_id),
         {:ok, person} <- Guests.person_of(login) do
      mine = MapSet.new(person.roles, & &1.external_system_id)

      cond do
        image.external_system_id -> MapSet.member?(mine, image.external_system_id)
        image.person_id == person.id -> true
        is_nil(GuestLogins.of_person(image.tenant_id, image.person_id)) -> true
        true -> shares_a_system?(image.tenant_id, image.person_id, mine)
      end
    else
      _other -> false
    end
  end

  defp shares_a_system?(tenant_id, person_id, mine) do
    SystemRole
    |> Ash.Query.filter(person_id == ^person_id)
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, roles} ->
        Enum.any?(roles, &MapSet.member?(mine, &1.external_system_id))

      {:error, error} ->
        Logger.error("Pictures: reading the parts of #{person_id} failed: #{inspect(error)}")
        false
    end
  end
end
