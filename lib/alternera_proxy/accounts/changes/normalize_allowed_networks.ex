defmodule AlterneraProxy.Accounts.Changes.NormalizeAllowedNetworks do
  @moduledoc """
  Checks a proxy user's `allowed_networks` and stores each entry in
  canonical form (`AlterneraProxy.IpBlock.to_string/1`: host bits cleared,
  no `/32` or `/128` on a single address), without duplicates. An entry
  that is not an address or a CIDR block refuses the write, naming it:
  a typo in a restriction that silently allowed nothing, or everything,
  would look like a working setting.
  """

  use Ash.Resource.Change

  alias AlterneraProxy.IpBlock

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :allowed_networks) do
      changeset
      |> Ash.Changeset.get_attribute(:allowed_networks)
      |> List.wrap()
      |> normalize()
      |> case do
        {:ok, networks} ->
          Ash.Changeset.force_change_attribute(changeset, :allowed_networks, networks)

        {:error, reason} ->
          Ash.Changeset.add_error(changeset, field: :allowed_networks, message: reason)
      end
    else
      changeset
    end
  end

  @doc """
  `entries` in canonical form, blanks dropped and duplicates removed, or the
  first entry that does not parse.
  """
  @spec normalize([String.t()]) :: {:ok, [String.t()]} | {:error, String.t()}
  def normalize(entries) do
    entries
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case IpBlock.parse(entry) do
        {:ok, block} -> {:cont, {:ok, [IpBlock.to_string(block) | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, networks} -> {:ok, networks |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end
end
