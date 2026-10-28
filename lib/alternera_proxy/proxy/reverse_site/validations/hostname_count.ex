defmodule AlterneraProxy.Proxy.ReverseSite.Validations.HostnameCount do
  @moduledoc """
  Refuses a `hostnames` argument that names more than 50 distinct hostnames.

  Hostnames are unique across the installation and the first claim wins, so
  an unbounded list lets one site take an unbounded share of the namespace
  and makes every collision check under the global mutation lock scale with
  it. The count is taken after the same normalisation `ManageHostnames` applies
  (trim, lowercase, trailing dot stripped) and counts a repeated name once.

  Only the `hostnames` argument is checked. On `:update` it is optional, and
  when it is left out the site's stored hostnames are not looked at, so a
  site that already holds more stays editable in its other fields.
  """
  use Ash.Resource.Validation

  require Logger

  # Bounds how many hostnames one reverse site may claim.
  @max_hostnames 50

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_argument(changeset, :hostnames) do
      nil ->
        :ok

      hostnames ->
        count = hostnames |> Enum.map(&normalize/1) |> Enum.uniq() |> length()

        if count > @max_hostnames do
          Logger.warning(
            "Refused reverse site for tenant #{inspect(changeset.tenant)}: " <>
              "#{count} hostnames, at most #{@max_hostnames} allowed"
          )

          {:error,
           field: :hostnames, message: "a site can have at most #{@max_hostnames} hostnames"}
        else
          :ok
        end
    end
  end

  defp normalize(hostname) do
    hostname
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> String.trim_trailing(".")
  end
end
