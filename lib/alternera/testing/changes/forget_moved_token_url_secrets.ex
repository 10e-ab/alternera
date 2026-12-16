defmodule Alternera.Testing.Changes.ForgetMovedTokenUrlSecrets do
  @moduledoc """
  A variable an auth profile's `token_url` names (`{{IDP_BASE}}/oauth/token`)
  decides where the profile's client secret, password or refresh token is
  sent (`Testing.AuthTokenFetcher` resolves it for the environment it
  fetches for). Auth profiles are written by tenant admins only, because
  they hold live credentials; variables are written by test admins too.

  A test admin may still change such a variable, but a write below
  `tenant_admin` that can move the token URL to another scheme, host or
  port makes every profile naming it forget its stored secrets and switches
  it off (`AuthProfile`'s `:forget_secrets`), in the same transaction: the
  credentials never go to a destination a tenant admin did not enter them
  for, and a tenant admin enters them again and switches the profile back
  on. A value change that keeps the origin (a new path on the same host)
  forgets nothing. A new variable, a changed key, scope, environment or
  secret flag, and a secret variable's value count as a move, since their
  effect on the URL is not compared here.

  Writes by a tenant admin, and writes without an actor or without
  authorization (seeds, imports the proxy runs itself, the system actor),
  are not checked.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Testing.AuthProfile
  alias Alternera.VariablePlaceholders

  @watched [:key, :value, :encrypted_value, :is_global, :environment_id, :is_secret]
  @layout [:key, :is_global, :environment_id, :is_secret, :encrypted_value]

  @impl true
  def change(changeset, _opts, context) do
    if checked?(changeset, context) do
      changeset
      |> Ash.Changeset.after_action(fn changeset, variable ->
        forget_moved(changeset, variable)
      end)
      |> Ash.Changeset.after_transaction(fn
        changeset, {:ok, variable} = result ->
          # The profile's own hook cleared its caches before this transaction
          # committed, where a reader could cache it again, secrets and all.
          recache_after_commit(changeset, variable)
          result

        _changeset, result ->
          result
      end)
    else
      changeset
    end
  end

  defp checked?(changeset, context) do
    actor = context.actor
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id) || context.tenant

    cond do
      context.authorize? == false or is_nil(actor) or Map.get(actor, :system) == true -> false
      not destination_write?(changeset) -> false
      EffectiveRole.one_of?(actor, tenant_id, [:tenant_admin]) -> false
      true -> true
    end
  end

  defp destination_write?(%{action_type: :create}), do: true

  defp destination_write?(changeset),
    do: Enum.any?(@watched, &Ash.Changeset.changing_attribute?(changeset, &1))

  defp forget_moved(changeset, variable) do
    keys = Enum.uniq([variable.key | old_keys(changeset)])

    with {:ok, profiles} <- token_url_profiles(variable.tenant_id) do
      profiles
      |> Enum.filter(fn profile ->
        Enum.any?(keys, &names?(profile, &1)) and moved?(profile, changeset, variable)
      end)
      |> Enum.reduce_while({:ok, variable}, fn profile, acc ->
        case forget(profile, variable) do
          :ok -> {:cont, acc}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  defp recache_after_commit(changeset, variable) do
    keys = Enum.uniq([variable.key | old_keys(changeset)])

    case token_url_profiles(variable.tenant_id) do
      {:ok, profiles} ->
        profiles
        |> Enum.filter(fn profile -> Enum.any?(keys, &names?(profile, &1)) end)
        |> Enum.each(&AuthProfile.forget_cached/1)

      {:error, _logged} ->
        :ok
    end
  end

  defp old_keys(%{action_type: :update, data: data}), do: [data.key]
  defp old_keys(_changeset), do: []

  # Only a plain value change is compared; anything else may change which
  # value the URL resolves to, so it counts as a move.
  defp moved?(profile, %{action_type: :update} = changeset, variable) do
    if Enum.any?(@layout, &Ash.Changeset.changing_attribute?(changeset, &1)) or
         variable.is_secret do
      true
    else
      origin(profile.token_url, variable.key, changeset.data.value) !=
        origin(profile.token_url, variable.key, variable.value)
    end
  end

  defp moved?(_profile, _changeset, _variable), do: true

  # The token URL's scheme, host and port with this one variable filled in.
  # A URL whose origin still holds another placeholder, or does not parse,
  # has none: two such are equal only if the values were equal.
  defp origin(url, key, value) when is_binary(value) do
    resolved = String.replace(url, "{{#{key}}}", value)

    case URI.parse(resolved) do
      %URI{scheme: scheme, host: host, port: port}
      when is_binary(scheme) and is_binary(host) and host != "" ->
        if String.contains?(host, "{{"),
          do: {:unresolved, value},
          else: {String.downcase(scheme), String.downcase(host), port}

      _ ->
        {:unresolved, value}
    end
  end

  defp origin(_url, _key, value), do: {:unresolved, value}

  defp forget(profile, variable) do
    Logger.warning(
      "Variable #{variable.key} in tenant #{variable.tenant_id} moved the token URL of " <>
        "auth profile #{profile.id}: its stored secrets are forgotten and it is switched off"
    )

    profile
    |> Ash.Changeset.for_update(:forget_secrets, %{}, tenant: profile.tenant_id)
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, _profile} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Variable #{variable.key}: could not forget the secrets of auth profile " <>
            "#{profile.id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp names?(%{token_url: url}, key) when is_binary(key),
    do: key in VariablePlaceholders.extract_variables(url)

  defp names?(_profile, _key), do: false

  defp token_url_profiles(tenant_id) do
    AuthProfile
    |> Ash.Query.filter(contains(token_url, "{{"))
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, profiles} ->
        {:ok, profiles}

      {:error, error} ->
        Logger.error(
          "Variable write: could not read the auth profiles of tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end
end
