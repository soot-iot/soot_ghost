defmodule SootGhost.Brain do
  @moduledoc """
  The agent's loop: events in, one wake at a time, activity out.

      event ──▶ inbox ──▶ wake ──▶ Epix.Session.run ──▶ answer
                 ▲          │            │
                 │          │            └─ Lua ─▶ soot.* / ghost.* ─▶ device
      ghost.wake_in ◀───────┘
                            └─ every step ─▶ SootGhost.Reporter ─▶ backend

  ## A wake

  1. Something calls `SootGhost.notify/4` (or a `SootGhost.Sources` handler
     does). The event goes into the `SootGhost.Inbox`.
  2. After `:settle_ms`, so that events arriving together are seen together,
     the brain takes up to `:events_per_wake` events, defines the ready-made
     Lua tools for what the device offers right now, and builds the wake
     prompt (`SootGhost.Prompt.wake/2`) from the events and its
     `SootGhost.Memory`.
  3. The prompt is run through an `Epix.Session` to completion. The model may
     answer at once or call tools first, up to the session's `:max_steps`.
  4. The model's final sentence is kept as the wake's outcome, the
     conversation is thrown away, and if more events arrived meanwhile the
     next wake starts after `:min_interval_ms`.

  Only one wake runs at a time; the brain itself stays responsive (events
  keep queueing, `status/1` answers, notes are taken) while the model thinks.

  ## Options

  Given to `SootGhost.start_link/1`:

    * `:device` — the `SootGhost.Device` the agent acts on.
    * `:session` — `Epix.Session` options: the model backend and its limits
      (from `SootGhost.Provider`), plus anything else a session takes.
    * `:profile` — `:embedded` (default) or `:full`; see `SootGhost.Tools`.
    * `:reporters` — where activity goes; see `SootGhost.Reporter`.
    * `:name` — what the device is called in the system prompt (default: the
      name the device gives itself, for a Soot device its serial).
    * `:persona` — extra standing instructions for the system prompt: what
      this device is for and what the agent should care about.
    * `:policy`, `:max_effects`, `:action_timeout` — the guard rails of
      `SootGhost.Lua.SootApi`.
    * `:hidden_streams` — streams not offered to the agent (default
      `["ghost_activity"]`, its own activity log).
    * `:inbox_limit` (16), `:events_per_wake` (6), `:event_chars` (240).
    * `:settle_ms` (300), `:min_interval_ms` (1000), `:error_backoff_ms`
      (30000) before the next wake after a failed one.
    * `:wake_timeout_ms` (600000) — a wake still running after this is
      cancelled; one that does not stop within 30 s more has its session
      replaced.
    * `:tick_interval_ms` — wake the agent this often with a `tick` event even
      if nothing happened (default `nil`: only events wake it).
    * `:boot_event` — queue a `boot` event at start (default `true`).
    * `:carry_context` — keep the conversation across wakes and let Epix
      compact it, instead of starting clean each time (default `false`; only
      sensible with a large context window).
    * `:memory` — `SootGhost.Memory.new/1` options.
    * `:memory_path` — a file the notes are saved to, e.g.
      `"/data/soot_ghost/memory"`.
    * `:on_event` — `(Epix.Event.t() -> any)`, called with every harness event
      including token deltas, for a live display.
  """

  use GenServer
  require Logger

  alias Epix.Session
  alias SootGhost.{Device, Inbox, Memory, Prompt, Tools}
  alias SootGhost.Lua.{GhostApi, SootApi}
  alias SootGhost.Reporter.Server, as: Reporter

  @max_self_wakes 4
  @cancel_grace_ms 30_000

  # ─── client ──────────────────────────────────────────────────────────

  # `:name` in the options is what the device is called in the prompt; the
  # process is registered under `:brain_name`.
  def start_link(opts) do
    case opts[:brain_name] do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec notify(GenServer.server(), Inbox.Event.t()) :: :ok
  def notify(brain, %Inbox.Event{} = event), do: GenServer.cast(brain, {:notify, event})

  @spec note(GenServer.server(), String.t()) :: :ok
  def note(brain, text) when is_binary(text), do: GenServer.cast(brain, {:note, text})

  @spec forget(GenServer.server(), pos_integer()) :: :ok
  def forget(brain, index), do: GenServer.cast(brain, {:forget, index})

  @spec notes(GenServer.server()) :: [Memory.note()]
  def notes(brain), do: GenServer.call(brain, :notes)

  @spec wake_in(GenServer.server(), integer(), String.t()) :: :ok | {:error, String.t()}
  def wake_in(brain, seconds, why), do: GenServer.call(brain, {:wake_in, seconds, why})

  @spec status(GenServer.server()) :: map()
  def status(brain), do: GenServer.call(brain, :status)

  @doc "Waits until the agent is idle with an empty inbox and all activity is delivered."
  @spec settle(GenServer.server(), timeout()) :: :ok | {:error, :timeout}
  def settle(brain, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_settle(brain, deadline)
  end

  defp do_settle(brain, deadline) do
    case GenServer.call(brain, :settled?) do
      {true, reporter} ->
        Reporter.flush(reporter)

      {false, _reporter} ->
        if System.monotonic_time(:millisecond) > deadline do
          {:error, :timeout}
        else
          Process.sleep(10)
          do_settle(brain, deadline)
        end
    end
  end

  # ─── server ──────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    {:ok, reporter} = Reporter.start_link(reporters: opts[:reporters])
    budget = :counters.new(1, [])
    device = Device.normalize(opts[:device])

    state = %{
      opts: opts,
      device: device,
      reporter: reporter,
      budget: budget,
      session: nil,
      inbox: Inbox.new(Keyword.get(opts, :inbox_limit, 16)),
      memory: load_memory(opts),
      dirty: false,
      run: nil,
      scheduled: false,
      self_wakes: 0,
      tools_hash: nil,
      last: nil
    }

    state = %{state | session: start_session(state)}
    schedule_tick(opts)

    state =
      if Keyword.get(opts, :boot_event, true) do
        push(
          state,
          Inbox.event(:boot, "You just started (the device booted or you were restarted).",
            key: :boot
          )
        )
      else
        state
      end

    {:ok, state}
  end

  @impl true
  def handle_cast({:notify, event}, state), do: {:noreply, push(state, event)}

  def handle_cast({:note, text}, state) do
    Reporter.input(state.reporter, {:note, Memory.clip(text, state.memory.note_chars)})
    {:noreply, %{state | memory: Memory.note(state.memory, text), dirty: true}}
  end

  def handle_cast({:forget, index}, state),
    do: {:noreply, %{state | memory: Memory.forget(state.memory, index), dirty: true}}

  @impl true
  def handle_call(:notes, _from, state), do: {:reply, state.memory.notes, state}

  def handle_call({:wake_in, seconds, why}, _from, state) do
    if state.self_wakes >= @max_self_wakes do
      {:reply, {:error, "already #{@max_self_wakes} wake-ups pending"}, state}
    else
      seconds = seconds |> max(5) |> min(86_400)
      Process.send_after(self(), {:self_wake, Memory.clip(why, 160)}, seconds * 1_000)
      {:reply, :ok, %{state | self_wakes: state.self_wakes + 1}}
    end
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       state: if(state.run, do: :thinking, else: :idle),
       wake: state.memory.wake,
       queued: Inbox.size(state.inbox),
       notes: Enum.map(state.memory.notes, & &1.text),
       outcomes: state.memory.outcomes,
       last: state.last
     }, state}
  end

  def handle_call(:settled?, _from, state) do
    settled = is_nil(state.run) and not state.scheduled and Inbox.empty?(state.inbox)
    {:reply, {settled, state.reporter}, state}
  end

  @impl true
  def handle_info(:wake, %{run: nil} = state) do
    state = %{state | scheduled: false}
    if Inbox.empty?(state.inbox), do: {:noreply, state}, else: {:noreply, start_wake(state)}
  end

  def handle_info(:wake, state), do: {:noreply, %{state | scheduled: false}}

  def handle_info({:wake_result, number, result}, %{run: %{number: number}} = state) do
    Process.demonitor(state.run.ref, [:flush])
    {:noreply, finish_wake(state, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{run: %{ref: ref}} = state) do
    {:noreply, finish_wake(state, {:error, {:wake_crashed, reason}})}
  end

  def handle_info({:wake_timeout, number}, %{run: %{number: number} = run} = state) do
    Logger.warning("SootGhost: wake ##{number} exceeded its time limit, cancelling")
    _ = Session.cancel(state.session)
    Process.send_after(self(), {:wake_kill, number}, @cancel_grace_ms)
    {:noreply, %{state | run: %{run | cancelled: true}}}
  end

  def handle_info({:wake_kill, number}, %{run: %{number: number} = run} = state) do
    Logger.error("SootGhost: wake ##{number} did not stop, replacing the session")
    Process.demonitor(run.ref, [:flush])
    Process.exit(run.pid, :kill)
    Process.unlink(state.session)
    Process.exit(state.session, :kill)
    state = %{state | session: nil}
    state = %{state | session: start_session(state), tools_hash: nil}
    {:noreply, finish_wake(state, {:error, :wake_timeout})}
  end

  def handle_info({:self_wake, why}, state) do
    state = %{state | self_wakes: max(state.self_wakes - 1, 0)}
    {:noreply, push(state, Inbox.event(:timer, "You asked to be woken: " <> why))}
  end

  def handle_info(:tick, state) do
    schedule_tick(state.opts)
    event = Inbox.event(:tick, "Routine check. Nothing in particular happened.", key: :tick)
    {:noreply, push(state, event)}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ─── events ──────────────────────────────────────────────────────────

  defp push(state, event) do
    state = %{state | inbox: Inbox.push(state.inbox, event)}
    schedule_wake(state, Keyword.get(state.opts, :settle_ms, 300))
  end

  defp schedule_wake(%{run: nil, scheduled: false} = state, delay) do
    Process.send_after(self(), :wake, delay)
    %{state | scheduled: true}
  end

  defp schedule_wake(state, _delay), do: state

  defp schedule_tick(opts) do
    case opts[:tick_interval_ms] do
      ms when is_integer(ms) and ms > 0 -> Process.send_after(self(), :tick, ms)
      _ -> :ok
    end
  end

  # ─── a wake ──────────────────────────────────────────────────────────

  defp start_wake(state) do
    opts = state.opts
    {events, dropped, inbox} = Inbox.take(state.inbox, Keyword.get(opts, :events_per_wake, 6))
    {number, memory} = Memory.begin_wake(state.memory)
    carry? = Keyword.get(opts, :carry_context, false)

    definitions = Tools.definitions(describe(state.device), hidden_streams(opts))
    hash = :erlang.phash2(definitions)

    for {name, message} <- Tools.sync(Session.sandbox(state.session), definitions) do
      Logger.warning("SootGhost: ready-made tool #{name} does not compile: #{message}")
    end

    if !carry?, do: Session.reset(state.session)
    :counters.put(state.budget, 1, 0)

    prompt =
      Prompt.wake(
        %{
          number: number,
          at: DateTime.utc_now(),
          events: events,
          dropped: dropped,
          memory: memory,
          # With a carried conversation the list is repeated only when it changed.
          tools: if(carry? and hash == state.tools_hash, do: nil, else: definitions)
        },
        Keyword.take(opts, [:event_chars, :tools_max])
      )

    Reporter.input(state.reporter, {:wake_started, number, events, dropped})
    Reporter.status(state.reporter, :thinking)

    brain = self()
    session = state.session
    emit = emit_fun(state.reporter, opts[:on_event])

    {pid, ref} =
      spawn_monitor(fn ->
        send(brain, {:wake_result, number, Session.run(session, prompt, emit: emit)})
      end)

    Process.send_after(
      self(),
      {:wake_timeout, number},
      Keyword.get(opts, :wake_timeout_ms, 600_000)
    )

    %{
      state
      | inbox: inbox,
        memory: memory,
        tools_hash: hash,
        run: %{number: number, pid: pid, ref: ref, started: now_ms(), cancelled: false}
    }
  end

  defp finish_wake(%{run: run} = state, result) do
    elapsed = now_ms() - run.started

    result =
      if run.cancelled and match?({:error, :cancelled}, result),
        do: {:error, :wake_timeout},
        else: result

    Reporter.input(state.reporter, {:wake_done, result, elapsed})
    Reporter.status(state.reporter, :idle)

    :telemetry.execute([:soot_ghost, :wake], %{duration_ms: elapsed}, %{
      wake: run.number,
      ok: match?({:ok, _}, result)
    })

    outcome =
      case result do
        {:ok, text} -> text
        {:error, reason} -> "failed: " <> SootGhost.Lua.Value.reason(reason)
      end

    state = %{
      state
      | memory: Memory.outcome(state.memory, run.number, outcome),
        run: nil,
        last: %{wake: run.number, result: result, duration_ms: elapsed}
    }

    state = persist(state)

    delay =
      case result do
        {:ok, _} -> Keyword.get(state.opts, :min_interval_ms, 1_000)
        {:error, _} -> Keyword.get(state.opts, :error_backoff_ms, 30_000)
      end

    if Inbox.empty?(state.inbox), do: state, else: schedule_wake(state, delay)
  end

  # Token deltas go to the live display only; finished steps to the reporters.
  defp emit_fun(reporter, on_event) do
    fn event ->
      if is_function(on_event, 1), do: on_event.(event)

      case event do
        {:text_delta, _} -> :ok
        {:reasoning_delta, _} -> :ok
        event -> Reporter.input(reporter, {:event, event})
      end
    end
  end

  defp describe(nil), do: nil

  defp describe(device) do
    Device.call(device, :describe, [])
  rescue
    exception ->
      Logger.warning("SootGhost: describing the device failed: #{Exception.message(exception)}")
      Device.empty_description()
  catch
    :exit, _ -> Device.empty_description()
  end

  defp hidden_streams(opts), do: Keyword.get(opts, :hidden_streams, ["ghost_activity"])

  # ─── the session ─────────────────────────────────────────────────────

  defp start_session(state) do
    opts = state.opts
    profile = Keyword.get(opts, :profile, :embedded)
    reporter = state.reporter

    apis =
      if state.device do
        soot = %{
          device: state.device,
          policy: opts[:policy],
          budget: state.budget,
          max_effects: Keyword.get(opts, :max_effects, 8),
          action_timeout: Keyword.get(opts, :action_timeout, 4_000),
          on_effect: fn effect -> Reporter.input(reporter, {:effect, effect}) end
        }

        [{SootApi, soot}, {GhostApi, %{brain: self()}}]
      else
        [{GhostApi, %{brain: self()}}]
      end

    session_opts =
      (opts[:session] || [])
      |> Keyword.put_new_lazy(:system_prompt, fn ->
        name = opts[:name] || (state.device && describe(state.device)[:name])
        Prompt.system(profile: profile, name: name, persona: opts[:persona])
      end)
      |> Keyword.put_new_lazy(:tools, fn -> Tools.specs(profile) end)
      |> Keyword.update(:apis, apis, &(apis ++ &1))

    {:ok, session} = Session.start_link(session_opts)
    session
  end

  # ─── memory on disk ──────────────────────────────────────────────────

  defp load_memory(opts) do
    memory = Memory.new(opts[:memory] || [])

    with path when is_binary(path) <- opts[:memory_path],
         {:ok, binary} <- File.read(path) do
      Memory.load(memory, binary)
    else
      _ -> memory
    end
  end

  defp persist(%{dirty: false} = state), do: state

  defp persist(%{opts: opts, memory: memory} = state) do
    with path when is_binary(path) <- opts[:memory_path] do
      tmp = path <> ".tmp"

      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(tmp, Memory.dump(memory)),
           :ok <- File.rename(tmp, path) do
        :ok
      else
        {:error, reason} -> Logger.warning("SootGhost: could not save memory: #{inspect(reason)}")
      end
    end

    %{state | dirty: false}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
