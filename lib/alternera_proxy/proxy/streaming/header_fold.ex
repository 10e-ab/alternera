defmodule AlterneraProxy.Proxy.Streaming.HeaderFold do
  @moduledoc """
  How a repeated header field folds into one value of a head map.

  RFC 9110 §5.3 lets a recipient combine repeated fields with `", "`, but
  `Cookie` is the exception: RFC 6265 §5.4 sends one `Cookie` header with
  its pairs separated by `"; "`, and RFC 9113 §8.2.3 says that split
  `cookie` fields of an HTTP/2 request are joined with `"; "` again. A
  `", "` join would glue the last value of one header to the first name of
  the next (`a=1, b=2` reads as cookie `a` with the value `1, b=2`).
  `Set-Cookie` is never folded at all; its callers keep it a list.
  """

  @doc """
  The separator for a repeated field of this (any-case) name.
  """
  @spec separator(String.t() | atom()) :: String.t()
  def separator(name) do
    if cookie?(name), do: "; ", else: ", "
  end

  @doc """
  Appends `value` to the `existing` folded value of the field `name`.
  """
  @spec join(String.t() | atom(), String.t(), String.t()) :: String.t()
  def join(name, existing, value), do: existing <> separator(name) <> value

  defp cookie?("cookie"), do: true
  defp cookie?(name) when is_binary(name), do: AlterneraProxy.HeaderUtils.lower?(name, "cookie")
  defp cookie?(name), do: cookie?(to_string(name))
end
