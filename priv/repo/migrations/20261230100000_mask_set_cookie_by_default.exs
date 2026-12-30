defmodule Alternera.Repo.Migrations.MaskSetCookieByDefault do
  @moduledoc """
  `set-cookie` joined the headers masked by default: `cookie` was masked,
  and the response that issued the same session was shown. A tenant is
  created with a copy of the default list, so one that still has the old
  default, in any order, gets the name too. A list an admin has changed is
  left as it is.

  `down` takes the name out of the lists that equal the new default.

  Written by hand: no resource attribute changed, so `mix ash.codegen` has
  nothing to generate.
  """

  use Ecto.Migration

  # The default as it was, kept here: the configured one changes with time.
  @old_default ~w(authorization cookie x-api-key x-auth-token api-key access-token
                  authentication proxy-authorization client-secret client_secret)

  def up, do: execute(up_sql())

  def down, do: execute(down_sql())

  @doc false
  def up_sql do
    """
    UPDATE tenants SET mask_headers = array_append(mask_headers, 'set-cookie')
    WHERE #{same_names(@old_default)}
    """
  end

  @doc false
  def down_sql do
    """
    UPDATE tenants SET mask_headers = array_remove(mask_headers, 'set-cookie')
    WHERE #{same_names(@old_default ++ ["set-cookie"])}
    """
  end

  defp same_names(names) do
    list = "ARRAY[" <> Enum.map_join(names, ", ", &"'#{&1}'") <> "]::text[]"
    "mask_headers::text[] @> #{list} AND mask_headers::text[] <@ #{list}"
  end
end
