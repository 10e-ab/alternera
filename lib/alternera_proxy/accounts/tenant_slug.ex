defmodule AlterneraProxy.Accounts.TenantSlug do
  @moduledoc """
  A tenant's slug: the short, stable name the installation's own config uses
  to name a tenant, where the database id differs
  between installations and the tenant's `name` is free text that a rename
  changes.

  A slug is lower-case letters, digits and dashes, starting with a letter or
  digit, at most 63 characters (`format/0`). A new tenant gets one derived
  from its name (`derive/1`: accents dropped, every other run of characters a
  dash, `tenant` when nothing is left), made unique with a `-2`, `-3`, …
  suffix (`available/2`); an admin may change it on the tenant's Overview.
  The migration that added it backfilled existing tenants with a frozen
  copy of the same rules, in creation order. Only a super admin changes a
  slug (the tenant's update policy).
  """

  @format ~r/\A[a-z0-9][a-z0-9-]{0,62}\z/
  @max 63
  @max_tries 1000

  @doc "The pattern a slug matches."
  @spec format() :: Regex.t()
  def format, do: @format

  @doc "Whether `value` is a well-formed slug."
  @spec valid?(term()) :: boolean()
  def valid?(value) when is_binary(value), do: Regex.match?(@format, value)
  def valid?(_value), do: false

  @doc """
  The slug a tenant called `name` starts from, before it is made unique.

      iex> AlterneraProxy.Accounts.TenantSlug.derive("ACME")
      "acme"
      iex> AlterneraProxy.Accounts.TenantSlug.derive("Göteborg Energi AB")
      "goteborg-energi-ab"
      iex> AlterneraProxy.Accounts.TenantSlug.derive("***")
      "tenant"
  """
  @spec derive(String.t()) :: String.t()
  def derive(name) when is_binary(name) do
    name
    |> String.normalize(:nfd)
    |> String.replace(~r/\p{Mn}/u, "")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, @max)
    |> String.trim_trailing("-")
    |> case do
      "" -> "tenant"
      slug -> slug
    end
  end

  @doc """
  The first of `base`, `base-2`, … `base-1000` for which `taken?` is false,
  cut so that the suffix still fits in 63 characters. Raises when all of
  them are taken, rather than search for ever.
  """
  @spec available(String.t(), (String.t() -> boolean())) :: String.t()
  def available(base, taken?) when is_binary(base) and is_function(taken?, 1) do
    1..@max_tries
    |> Stream.map(&candidate(base, &1))
    |> Enum.find(&(not taken?.(&1))) ||
      raise ArgumentError, "no free tenant slug from #{inspect(base)} in #{@max_tries} tries"
  end

  defp candidate(base, 1), do: base

  defp candidate(base, n) do
    suffix = "-#{n}"

    base
    |> String.slice(0, @max - String.length(suffix))
    |> String.trim_trailing("-")
    |> Kernel.<>(suffix)
  end
end
