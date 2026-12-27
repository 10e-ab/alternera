defmodule Alternera.Proxy.ReverseSite.Validations.ClientSecretHeaders do
  @moduledoc """
  The headers of the `:client_secret` sign-in method are two different ones,
  and neither is `authorization`, which holds the credentials of other
  methods. At a site that also accepts `:api_key`, neither is the API key's
  header: a key in it would be tried as half of a pair too, and refused.
  """
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    id = Ash.Changeset.get_attribute(changeset, :client_id_header)
    secret = Ash.Changeset.get_attribute(changeset, :client_secret_header)
    key = api_key_header(changeset)

    cond do
      id == "authorization" ->
        {:error, field: :client_id_header, message: "cannot be authorization"}

      secret == "authorization" ->
        {:error, field: :client_secret_header, message: "cannot be authorization"}

      is_binary(id) and id == secret ->
        {:error,
         field: :client_secret_header, message: "must be another header than the client ID's"}

      is_binary(key) and key in [id, secret] ->
        {:error,
         field: :api_key_header,
         message: "must be another header than the client ID's and the client secret's"}

      true ->
        :ok
    end
  end

  # The API key's header, at a site that accepts both methods.
  defp api_key_header(changeset) do
    methods = Ash.Changeset.get_attribute(changeset, :sign_in_methods) || []

    if :api_key in methods and :client_secret in methods,
      do: Ash.Changeset.get_attribute(changeset, :api_key_header)
  end
end
