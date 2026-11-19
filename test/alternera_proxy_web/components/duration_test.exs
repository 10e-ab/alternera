defmodule AlterneraProxyWeb.Components.DurationTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]
  import Phoenix.Component, only: [sigil_H: 2]

  alias AlterneraProxyWeb.Components.Duration

  describe "format_us/2" do
    test "steps the unit up with the figure" do
      assert Duration.format_us(0) == "0 µs"
      # Measured, but under a microsecond: not none.
      assert Duration.format_us(0.3) == "<1 µs"
      assert Duration.format_us(0.6) == "1 µs"
      assert Duration.format_us(840) == "840 µs"
      assert Duration.format_us(999.6) == "1.0 ms"
      assert Duration.format_us(4_200) == "4.2 ms"
      assert Duration.format_us(13_931) == "14 ms"
      assert Duration.format_us(866_000) == "866 ms"
      assert Duration.format_us(999_600) == "1.00 s"
      assert Duration.format_us(1_240_000) == "1.24 s"
      assert Duration.format_us(12_400_000) == "12.4 s"
      assert Duration.format_us(125_000_000) == "2 min 5 s"
      assert Duration.format_us(3_840_000_000) == "1 h 4 min"
    end

    test "never carries whole seconds into a 60th minute" do
      assert Duration.format_us(3_599_400_000) == "59 min 59 s"
      assert Duration.format_us(3_599_600_000) == "1 h 0 min"
    end

    test "takes a float, as an average arrives" do
      assert Duration.format_us(523.4) == "523 µs"
      assert Duration.format_us(1285.6) == "1.3 ms"
    end

    test "keeps the sign of a negative figure" do
      assert Duration.format_us(-4_200) == "-4.2 ms"
    end

    test "prints anything else as the blank" do
      assert Duration.format_us(nil) == "-"
      assert Duration.format_us(nil, "—") == "—"
      assert Duration.format_us("12", "") == ""
    end
  end

  describe "format_ms/2" do
    test "uses the same scale" do
      assert Duration.format_ms(0.84) == "840 µs"
      assert Duration.format_ms(250) == "250 ms"
      assert Duration.format_ms(5_000) == "5.00 s"
      assert Duration.format_ms(nil, "—") == "—"
    end
  end

  describe "duration_text/1" do
    test "shows the scaled figure with the exact one as its title" do
      assigns = %{}
      html = rendered_to_string(~H|<Duration.duration_text us={13_931} />|)

      assert html =~ "14 ms"
      assert html =~ ~s(title="13 931 µs")
    end

    test "leads the title with the label" do
      assigns = %{}
      html = rendered_to_string(~H|<Duration.duration_text us={13_931} label="Step" />|)
      assert html =~ ~s(title="Step: 13 931 µs")

      html = rendered_to_string(~H|<Duration.duration_text us={40} label="Step" />|)
      assert html =~ ~s(title="Step")
    end

    test "has no title when the figure is already exact" do
      assigns = %{}
      html = rendered_to_string(~H|<Duration.duration_text ms={0.5} />|)

      assert html =~ "500 µs"
      refute html =~ "title="
    end
  end
end
