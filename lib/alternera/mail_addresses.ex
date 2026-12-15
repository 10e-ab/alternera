defmodule Alternera.MailAddresses do
  @moduledoc """
  The addresses mail can be forwarded to (plan 072 phase 8): one per
  system and one per request, under the installation's inbound mail domain
  (`config :alternera, Alternera.MailAddresses, domain: …`, set from
  `ALTERNERA_MAIL_DOMAIN` in a release). Without a domain there are no
  addresses and nothing shows them.

  A system's address is `<key>.<tenant slug>@<domain>`; a request's is
  `req-<the last 8 hex digits of its id>.<tenant slug>@<domain>`. The
  tenant's slug in the address is what routes a mail to its tenant, and
  the part before the dot to the system or request in it
  (`Conversations.Inbound`).
  """

  require Logger

  @doc "The inbound domain, or nil when mail is not received."
  def domain do
    case Application.get_env(:alternera, __MODULE__, [])[:domain] do
      domain when is_binary(domain) and domain != "" -> String.downcase(domain)
      _ -> nil
    end
  end

  @doc "Whether this installation receives mail."
  def enabled?, do: domain() != nil

  @doc "A system's address, or nil without a domain."
  def system(slug, key) when is_binary(slug) and is_binary(key),
    do: address("#{String.downcase(key)}.#{slug}")

  @doc "A request's address, or nil without a domain."
  def request(slug, intake_id) when is_binary(slug) and is_binary(intake_id),
    do: address("req-#{request_suffix(intake_id)}.#{slug}")

  @doc "The part of a request's id its address carries."
  def request_suffix(intake_id),
    do: intake_id |> String.replace("-", "") |> String.slice(-8, 8) |> String.downcase()

  defp address(local) do
    case domain() do
      nil -> nil
      domain -> "#{local}@#{domain}"
    end
  end

  @doc """
  What an address names: `{:ok, slug, {:system, key}}`,
  `{:ok, slug, {:request, suffix}}`, or `:error` for an address of another
  domain or of no known shape.
  """
  def parse(address) when is_binary(address) do
    with domain when is_binary(domain) <- domain(),
         [local, ^domain] <- address |> String.trim() |> String.downcase() |> String.split("@"),
         [subject, slug] <- split_last(local, "."),
         true <- subject != "" and slug != "" do
      case subject do
        "req-" <> suffix when byte_size(suffix) == 8 -> {:ok, slug, {:request, suffix}}
        key -> {:ok, slug, {:system, key}}
      end
    else
      _ -> :error
    end
  end

  def parse(_address), do: :error

  defp split_last(text, separator) do
    case String.split(text, separator) do
      [_single] -> :error
      parts -> [parts |> Enum.drop(-1) |> Enum.join(separator), List.last(parts)]
    end
  end

  @doc "A tenant's slug, read as the system, or nil."
  def tenant_slug(tenant_id) do
    case Ash.get(Alternera.Accounts.Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        tenant.slug

      {:error, error} ->
        Logger.error("Mail addresses: reading tenant #{tenant_id} failed: #{inspect(error)}")
        nil
    end
  end

  @doc "A system's address by its tenant id, or nil."
  def for_system(tenant_id, %{key: key}) do
    if enabled?(),
      do: with(slug when is_binary(slug) <- tenant_slug(tenant_id), do: system(slug, key)),
      else: nil
  end

  @doc "A request's address by its tenant id, or nil."
  def for_request(tenant_id, %{id: id}) do
    if enabled?(),
      do: with(slug when is_binary(slug) <- tenant_slug(tenant_id), do: request(slug, id)),
      else: nil
  end
end
