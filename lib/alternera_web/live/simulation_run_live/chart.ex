defmodule AlterneraWeb.SimulationRunLive.Chart do
  @moduledoc """
  What a run sent over time, as bars drawn by the server: the whole planned
  time wide from the start, so the run fills it as it goes.

  The series' points (`Testing.Simulator.Results.series/1`) are merged into at
  most 60 bars. A failure is counted in the second its request left. One that
  failed before it left was not sent, so a bar is as high as the larger of
  the two. While a run goes, a request that has no answer yet is drawn as
  answered.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Tests.SimulationParts, only: [duration: 1, number: 1, plain: 1]

  alias AlterneraWeb.SimulationRunLive.Result

  @max_bars 60

  @left 40
  @right 1230
  @top 20
  @bottom 150

  @doc "The bars of `run` and what its axes show."
  @spec build(map()) :: map()
  def build(run) do
    total = Result.duration_s(run)
    point = Result.point_s(run)
    step = point * max(ceil(total / point / @max_bars), 1)
    last = ceil(total / step) - 1

    bars =
      run.series
      # What fails after the last request was sent belongs to the last bar.
      |> Enum.group_by(&min(div(&1["second"], step), last))
      |> Enum.sort()
      |> Enum.map(fn {index, points} ->
        %{
          from: index * step,
          to: min((index + 1) * step, total),
          sent: points |> Enum.map(&(&1["sent"] || 0)) |> Enum.sum(),
          failed: points |> Enum.map(&(&1["failed"] || 0)) |> Enum.sum()
        }
      end)

    planned = Result.planned_per_second(run) * step
    highest = bars |> Enum.map(&max(&1.sent, &1.failed)) |> Enum.max(fn -> 0 end)

    %{
      title: "Requests sent every #{step_words(step)}",
      total: total,
      bars: bars,
      planned: planned,
      max: round_up(max(planned, highest))
    }
  end

  defp step_words(1), do: "second"
  defp step_words(60), do: "minute"
  defp step_words(3600), do: "hour"
  defp step_words(step), do: duration(step)

  @doc "The axis' end for `highest`: an even number with one or two digits before its zeros."
  @spec round_up(number()) :: pos_integer()
  def round_up(highest) when highest <= 2, do: 2

  def round_up(highest) do
    scale = Integer.pow(10, highest |> :math.log10() |> floor())
    # Below ten a step of 1.2 would put a fraction on the axis.
    steps = if scale == 1, do: [2, 4, 6, 8, 10], else: [1, 1.2, 1.6, 2, 3, 4, 6, 8, 10]
    steps |> Enum.map(&round(&1 * scale)) |> Enum.find(&(&1 >= highest))
  end

  attr :run, :map, required: true

  @doc "The chart in its card, with its legend."
  def chart(assigns) do
    assigns =
      assign(assigns,
        chart: build(assigns.run),
        left: @left,
        right: @right,
        top: @top,
        bottom: @bottom
      )

    ~H"""
    <section id="run-chart" class="alternera-card space-y-2.5 p-4">
      <div class="flex flex-wrap items-center justify-between gap-x-6 gap-y-2">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">{@chart.title}</h2>
        <div class="flex flex-wrap items-center gap-4 text-xs text-gray-600 dark:text-gray-300">
          <span class="flex items-center gap-1.5">
            <svg width="12" height="12" aria-hidden="true">
              <rect width="12" height="12" class="fill-blue-600 dark:fill-blue-400" />
            </svg>
            Answered
          </span>
          <span class="flex items-center gap-1.5">
            <svg width="12" height="12" aria-hidden="true">
              <rect width="12" height="12" class="fill-orange-600 dark:fill-orange-400" />
            </svg>
            Failed
          </span>
          <span class="flex items-center gap-1.5">
            <svg width="20" height="12" aria-hidden="true">
              <line x1="0" x2="20" y1="6" y2="6" stroke-dasharray="5 3" class={planned_class()} />
            </svg>
            Planned
          </span>
        </div>
      </div>
      <svg
        viewBox="0 0 1240 176"
        role="img"
        aria-label={summary(@run, @chart)}
        class="block h-auto w-full"
      >
        <g :for={value <- [0, div(@chart.max, 2), @chart.max]}>
          <line
            x1={@left}
            x2={@right}
            y1={y(value, @chart)}
            y2={y(value, @chart)}
            class="stroke-gray-200 dark:stroke-gray-700"
          />
          <text x={@left - 8} y={y(value, @chart) + 4} text-anchor="end" class={text_class()}>
            {number(value)}
          </text>
        </g>
        <g :for={bar <- @chart.bars} data-bar={bar.from}>
          <title>{bar_words(bar)}</title>
          <rect
            :if={bar.sent > bar.failed}
            {box(bar, bar.failed, bar.sent, @chart)}
            class="fill-blue-600 dark:fill-blue-400"
          />
          <rect
            :if={bar.failed > 0}
            {box(bar, 0, bar.failed, @chart)}
            class="fill-orange-600 dark:fill-orange-400"
          />
        </g>
        <line
          x1={@left}
          x2={@right}
          y1={y(@chart.planned, @chart)}
          y2={y(@chart.planned, @chart)}
          stroke-dasharray="5 4"
          class={planned_class()}
        />
        <text
          :for={{x, anchor, words} <- times(@chart.total)}
          x={x}
          y="170"
          text-anchor={anchor}
          class={text_class()}
        >
          {words}
        </text>
      </svg>
    </section>
    """
  end

  defp text_class, do: "fill-gray-600 text-xs dark:fill-gray-300"
  defp planned_class, do: "stroke-gray-600 dark:stroke-gray-300"

  defp y(value, chart), do: Float.round(@bottom - value / chart.max * (@bottom - @top), 1)
  defp x(second, chart), do: @left + second / chart.total * (@right - @left)

  # A bar fills four fifths of its time.
  defp box(bar, low, high, chart) do
    width = x(bar.to, chart) - x(bar.from, chart)

    %{
      x: Float.round(x(bar.from, chart) + width / 10, 1),
      y: y(high, chart),
      width: Float.round(width * 0.8, 1),
      height: Float.round(y(low, chart) - y(high, chart), 1)
    }
  end

  defp times(total) do
    {unit, seconds} =
      cond do
        total < 120 -> {"s", 1}
        total < 7200 -> {"min", 60}
        true -> {"h", 3600}
      end

    [
      {@left + 2, "start", "0 #{unit}"},
      {div(@left + @right, 2), "middle", plain(total / 2 / seconds)},
      {@right, "end", "#{plain(total / seconds)} #{unit}"}
    ]
  end

  defp bar_words(bar),
    do: "From #{duration(bar.from)} on: #{number(bar.sent)} sent, #{number(bar.failed)} failed"

  defp summary(run, chart) do
    failed = Enum.sum(Enum.map(chart.bars, & &1.failed))
    sent = Enum.sum(Enum.map(chart.bars, & &1.sent))

    "#{chart.title}, over #{duration(Result.elapsed_s(run))} of #{duration(chart.total)}: " <>
      "#{number(sent)} sent, #{number(failed)} failed." <> worst(chart.bars, failed)
  end

  defp worst(_bars, 0), do: ""

  defp worst(bars, _failed) do
    bar = Enum.max_by(bars, & &1.failed)
    " Most failed from #{duration(bar.from)} on: #{number(bar.failed)}."
  end
end
