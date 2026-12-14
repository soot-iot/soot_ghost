defmodule SootGhost.Reporter.Log do
  @moduledoc """
  Writes the agent's activity to the log, one line per entry. For the bench.

      reporters: [{SootGhost.Reporter.Log, level: :info}]

  On a Nerves device this lands in RingLogger, so `RingLogger.attach` follows
  the agent live.
  """

  @behaviour SootGhost.Reporter

  require Logger

  @impl true
  def report(opts, %SootGhost.Activity{} = a) do
    cost = if a.tokens > 0, do: " [#{a.tokens} tok, #{a.duration_ms} ms]", else: ""
    mark = if a.ok, do: "", else: " FAILED"

    Logger.log(
      Keyword.get(opts, :level, :info),
      "ghost ##{a.wake}.#{a.step} #{a.kind}#{mark}: #{a.summary}#{cost}"
    )
  end

  @impl true
  def status(_opts, _status), do: :ok
end
