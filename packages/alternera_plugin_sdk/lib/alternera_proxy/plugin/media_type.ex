defmodule AlterneraProxy.Plugin.MediaType do
  @moduledoc """
  What kind of body a `Content-Type` names: JSON (`application/json`,
  `text/json`, any `+json` type), XML (`application/xml`, `text/xml`, any
  `+xml` type) or neither.
  """

  @doc """
  The media type without its parameters, trimmed and in lower case
  (`"Application/JSON; charset=utf-8"` → `"application/json"`); nil for nil.
  """
  @spec essence(String.t() | nil) :: String.t() | nil
  def essence(nil), do: nil

  def essence(value) when is_binary(value),
    do: value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

  @doc "`:json`, `:xml` or nil for a media type (`essence/1` first)."
  @spec kind(String.t() | nil) :: :json | :xml | nil
  def kind(value) do
    case essence(value) do
      nil -> nil
      type when type in ["application/json", "text/json"] -> :json
      type when type in ["application/xml", "text/xml"] -> :xml
      type -> suffix_kind(type)
    end
  end

  @doc """
  The plain media type of a kind, the one a body the proxy writes itself
  carries: `application/json`, `application/xml`.
  """
  @spec base_type(:json | :xml) :: String.t()
  def base_type(:json), do: "application/json"
  def base_type(:xml), do: "application/xml"

  defp suffix_kind(type) do
    cond do
      String.ends_with?(type, "+json") -> :json
      String.ends_with?(type, "+xml") -> :xml
      true -> nil
    end
  end
end
