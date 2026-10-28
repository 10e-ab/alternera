defmodule AlterneraProxy.Accounts.Changes.SetEncryptedSecret do
  @moduledoc """
  Applies a "keep on blank, clear on request" write-only secret argument pair
  to a Vault-encrypted attribute. Used twice on `InstallationSettings`'s
  `:set_email_settings` action — once for the SMTP password
  (`smtp_password`/`clear_smtp_password` → `smtp_password_encrypted`) and once
  for the OAuth2 client secret (`oauth_client_secret`/
  `clear_oauth_client_secret` → `oauth_client_secret_encrypted`) — rather than
  two copies of the same four-branch `cond`.

  Options (all required):

    * `:value_argument` — the write-only string argument carrying a new
      secret. `nil` or blank means "keep the currently stored value".
    * `:clear_argument` — the boolean argument that, when `true`, removes the
      stored value regardless of `:value_argument`.
    * `:target_attribute` — the `:binary` attribute the Vault-encrypted value
      is written to.

  Neither present (a blank/omitted value, `:clear_argument` false) leaves the
  target attribute untouched — this is the "keep the current secret" case.
  The action's `upsert_fields:` must be computed at call time to leave the
  target attribute out of the upsert when this case applies, so the upsert's
  `ON CONFLICT DO UPDATE` never overwrites the stored ciphertext with the
  (unset) default; see `AlterneraProxy.SystemSettings.put_email/1`, which
  builds that list for both secrets independently.
  """
  use Ash.Resource.Change

  @impl true
  def init(opts) do
    with {:ok, _} <- fetch_atom(opts, :value_argument),
         {:ok, _} <- fetch_atom(opts, :clear_argument),
         {:ok, _} <- fetch_atom(opts, :target_attribute) do
      {:ok, opts}
    end
  end

  defp fetch_atom(opts, key) do
    case Keyword.get(opts, key) do
      value when is_atom(value) and not is_nil(value) -> {:ok, value}
      _ -> {:error, "#{inspect(key)} is required and must be an atom"}
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    value_argument = Keyword.fetch!(opts, :value_argument)
    clear_argument = Keyword.fetch!(opts, :clear_argument)
    target_attribute = Keyword.fetch!(opts, :target_attribute)

    clear? = Ash.Changeset.get_argument(changeset, clear_argument) || false
    value = Ash.Changeset.get_argument(changeset, value_argument)

    cond do
      clear? ->
        Ash.Changeset.force_change_attribute(changeset, target_attribute, nil)

      is_binary(value) and String.trim(value) != "" ->
        Ash.Changeset.force_change_attribute(
          changeset,
          target_attribute,
          AlterneraProxy.Vault.encrypt!(value)
        )

      true ->
        changeset
    end
  end
end
