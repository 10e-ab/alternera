defmodule Alternera.Accounts.SignInMethods do
  @moduledoc """
  A client's sign-in methods (`Accounts.Client.auth_methods`) and
  which door can check each one. The user's one list says how the user
  proves who it is; each door checks the methods it can and ignores the
  rest:

  | method | forward proxy port | reverse site |
  |---|---|---|
  | `:password` | yes | no |
  | `:api_key` | no | yes (and the tenant's tokens minted from a key, and an existing client ID and secret) |
  | `:jwt` | no | yes (a trusted issuer's token for one of the user's subjects) |
  | `:client_cert` | yes | yes |
  | `:ip` | yes | yes, where the site accepts the client address |

  `auth_match` combines them per door: under `:any` one method the door
  can check is enough; under `:all` every method the door can check must
  pass for the same user. `:api_key` and `:jwt` travel in the same
  `Authorization` header, so under `:all` they count as one: either.

  Where the user may call from is not a method: that is `allowed_networks`
  (`Proxy.ClientNetworks`), shown as "Only from", which restricts whatever
  signed the user in and never identifies anyone.
  """

  @all [:password, :api_key, :jwt, :client_cert, :ip]
  @forward [:password, :client_cert, :ip]
  @reverse [:api_key, :jwt, :client_cert, :ip]

  @doc "Every method a client may have."
  @spec all() :: [atom()]
  def all, do: @all

  @doc "The methods in `methods` the forward proxy port can check."
  @spec forward([atom()]) :: [atom()]
  def forward(methods), do: Enum.filter(List.wrap(methods), &(&1 in @forward))

  @doc "The methods in `methods` a reverse site can check."
  @spec reverse([atom()]) :: [atom()]
  def reverse(methods), do: Enum.filter(List.wrap(methods), &(&1 in @reverse))

  @doc """
  The user method a reverse sign-in method (`Proxy.ReverseSignIn`) proves:
  a key, the tenant's token minted from one, and an existing client ID and
  secret (kept as a key of the client) prove `:api_key`.
  """
  @spec of_reverse_method(atom()) :: atom()
  def of_reverse_method(:api_key), do: :api_key
  def of_reverse_method(:tenant_token), do: :api_key
  def of_reverse_method(:client_secret), do: :api_key
  def of_reverse_method(:jwt), do: :jwt
  def of_reverse_method(:client_certificate), do: :client_cert
  def of_reverse_method(:client_address), do: :ip

  @doc "The label of a method, as the client form shows it."
  @spec label(atom()) :: String.t()
  def label(:password), do: "Password"
  def label(:api_key), do: "API key"
  def label(:jwt), do: "Token from a trusted issuer"
  def label(:client_cert), do: "Client certificate"
  def label(:ip), do: "IP address"
end
