defmodule SootGhost.Reporter.Server do
  @moduledoc false
  # Turns harness inputs into activity entries (`SootGhost.Activity.fold/2`) and
  # delivers them to the reporters, off the agent's path.

  use GenServer
  require Logger

  alias SootGhost.Activity

  # Inputs queued beyond this are dropped rather than growing without bound
  # behind a reporter that blocks (an ingest endpoint that is down).
  @max_queue 500

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  @spec input(GenServer.server(), Activity.input()) :: :ok
  def input(server, input) do
    with pid when is_pid(pid) <- GenServer.whereis(server),
         {:message_queue_len, len} when len < @max_queue <- Process.info(pid, :message_queue_len) do
      GenServer.cast(pid, {:input, input})
    else
      _ -> :ok
    end
  end

  @spec status(GenServer.server(), SootGhost.Reporter.status()) :: :ok
  def status(server, status), do: GenServer.cast(server, {:status, status})

  @doc "Waits until everything queued so far has been delivered."
  @spec flush(GenServer.server()) :: :ok
  def flush(server), do: GenServer.call(server, :flush, 30_000)

  @impl true
  def init(opts) do
    {:ok, %{reporters: SootGhost.Reporter.normalize(opts[:reporters]), fold: Activity.new()}}
  end

  @impl true
  def handle_cast({:input, input}, state) do
    {entries, fold} = Activity.fold(state.fold, input)
    for entry <- entries, reporter <- state.reporters, do: deliver(reporter, :report, entry)
    {:noreply, %{state | fold: fold}}
  end

  def handle_cast({:status, status}, state) do
    for {module, _arg} = reporter <- state.reporters,
        Code.ensure_loaded?(module) and function_exported?(module, :status, 2),
        do: deliver(reporter, :status, status)

    {:noreply, state}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, state}

  defp deliver({module, arg}, fun, value) do
    case apply(module, fun, [arg, value]) do
      {:error, reason} ->
        Logger.warning("SootGhost: #{inspect(module)}.#{fun} failed: #{inspect(reason)}")

      _ ->
        :ok
    end
  rescue
    exception ->
      Logger.warning(
        "SootGhost: #{inspect(module)}.#{fun} raised: #{Exception.message(exception)}"
      )
  catch
    kind, reason ->
      Logger.warning("SootGhost: #{inspect(module)}.#{fun} #{kind}: #{inspect(reason)}")
  end
end
