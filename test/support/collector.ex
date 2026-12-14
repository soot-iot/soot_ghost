defmodule SootGhost.Test.Collector do
  @moduledoc false
  # A reporter that sends everything to a test process.
  @behaviour SootGhost.Reporter

  @impl true
  def report(pid, activity) do
    send(pid, {:activity, activity})
    :ok
  end

  @impl true
  def status(pid, status), do: send(pid, {:ghost_status, status})

  @doc "The activity entries received so far, in order."
  def drain(acc \\ []) do
    receive do
      {:activity, activity} -> drain([activity | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
