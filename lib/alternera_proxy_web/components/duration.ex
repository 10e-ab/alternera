defmodule AlterneraProxyWeb.Components.Duration do
  @moduledoc """
  How the UI prints a measured time: one scale for the whole app, so a step
  that took 13 931 µs reads `14 ms` wherever it is shown.

  The unit steps up with the size of the figure, keeping two or three
  significant digits:

      840 µs · 4.2 ms · 866 ms · 1.24 s · 12.4 s · 2 min 5 s · 1 h 4 min

  `format_us/2` takes microseconds and `format_ms/2` milliseconds; both take
  an integer or a float (an average) and print anything else as the blank,
  `-` unless given. `<.duration_text us={…} />` (or `ms={…}`) renders the figure
  in a span whose title carries the exact value.

  A configured limit (a timeout the user typed in ms) is not a measurement:
  print it as written, not through here.
  """

  use Phoenix.Component

  @doc "Microseconds, scaled: `840 µs`, `4.2 ms`, `866 ms`, `1.24 s`."
  @spec format_us(term(), String.t()) :: String.t()
  def format_us(us, blank \\ "-")

  def format_us(us, _blank) when is_number(us) and us < 0, do: "-" <> format_us(-us)
  # A time measured below a microsecond (a nanosecond figure, scaled) is
  # not none: "0 µs" would read as unmeasured.
  def format_us(us, _blank) when is_number(us) and us > 0 and us < 0.5, do: "<1 µs"
  def format_us(us, _blank) when is_number(us) and us < 999.5, do: "#{round(us)} µs"
  def format_us(us, _blank) when is_number(us) and us < 9_950, do: "#{one(us / 1000)} ms"
  def format_us(us, _blank) when is_number(us) and us < 999_500, do: "#{round(us / 1000)} ms"
  def format_us(us, _blank) when is_number(us) and us < 9_995_000, do: "#{two(us / 1_000_000)} s"
  def format_us(us, _blank) when is_number(us) and us < 59_950_000, do: "#{one(us / 1_000_000)} s"

  # Up to the last figure that still rounds to 59 min 59 s: past it, whole
  # seconds would carry into "60 min 0 s".
  def format_us(us, _blank) when is_number(us) and us < 3_599_500_000 do
    seconds = round(us / 1_000_000)
    "#{div(seconds, 60)} min #{rem(seconds, 60)} s"
  end

  def format_us(us, _blank) when is_number(us) do
    minutes = round(us / 60_000_000)
    "#{div(minutes, 60)} h #{rem(minutes, 60)} min"
  end

  def format_us(_other, blank), do: blank

  @doc "Milliseconds, on the same scale as `format_us/2`."
  @spec format_ms(term(), String.t()) :: String.t()
  def format_ms(ms, blank \\ "-")
  def format_ms(ms, blank) when is_number(ms), do: format_us(ms * 1000, blank)
  def format_ms(_other, blank), do: blank

  @doc """
  A measured time, scaled (`format_us/2`), with the exact figure as its title
  after the `label`, if any: `Time on this exchange: 13 931 µs`. Give `us` or
  `ms`.
  """
  attr :us, :any, default: nil, doc: "microseconds"
  attr :ms, :any, default: nil, doc: "milliseconds, when the figure is held in ms"
  attr :label, :string, default: nil, doc: "what the time is, leading the title"
  attr :blank, :string, default: "-"
  attr :class, :any, default: "tabular-nums"
  attr :rest, :global

  def duration_text(assigns) do
    us = micros(assigns)

    title =
      case Enum.reject([assigns.label, exact(us)], &is_nil/1) do
        [] -> nil
        parts -> Enum.join(parts, ": ")
      end

    assigns = assign(assigns, text: format_us(us, assigns.blank), title: title)

    ~H"""
    <span class={@class} title={@title} {@rest}>{@text}</span>
    """
  end

  defp micros(%{us: us}) when is_number(us), do: us
  defp micros(%{ms: ms}) when is_number(ms), do: ms * 1000
  defp micros(_none), do: nil

  # The figure in its own unit with every digit, for the title; none when
  # the shown text already is exact.
  defp exact(us) when is_number(us) and us >= 999.5 do
    "#{us |> round() |> Integer.to_string() |> delimit()} µs"
  end

  defp exact(_us), do: nil

  defp delimit(digits) do
    digits
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1 ")
    |> String.reverse()
  end

  defp one(value), do: :erlang.float_to_binary(value / 1, decimals: 1)
  defp two(value), do: :erlang.float_to_binary(value / 1, decimals: 2)
end
