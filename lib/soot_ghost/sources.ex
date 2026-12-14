defmodule SootGhost.Sources do
  @moduledoc """
  Tells the agent what happens on the device.

  Two kinds of source, both optional, both configured through the ghost's
  `:sources` option:

      sources: [
        telemetry: :default,
        commands: [:ask],
        shadow: [:mode],
        topics: [:notices]
      ]

  ## `:telemetry`

  `:telemetry` events turned into inbox events. `:default` is the device
  runtime's own life signs:

  | event | the agent is told |
  | --- | --- |
  | `[:soot_device, :mqtt, :connect]` / `:disconnect` | MQTT connected / disconnected |
  | `[:soot_device, :enrollment, :stop]` | enrollment succeeded / failed |
  | `[:soot_device, :contract, :refresh, :stop]` | a new contract arrived, or the refresh failed (not "unchanged") |
  | `[:soot_device, :pipeline, :drop]` | telemetry rows were dropped, and why |
  | `[:mobius_smarts, :finding, :raised / :escalated / :cleared]` | a health finding, with its message |
  | `[:mobius_smarts, :health, :level_changed]` | the health level changed |

  Repeats of the same thing are coalesced while they wait (see
  `SootGhost.Inbox`). Drops on the ghost's own activity stream are not
  reported to it: an agent woken by its own reporting failing would report
  that too.

  Give a list instead to choose: each entry is `:default`, an event name
  (reported with its measurements), or `{event, fun}` where
  `fun.(measurements, metadata)` returns `{kind, text}`, `{kind, text, opts}`
  (see `SootGhost.Inbox.event/3`) or `nil` to ignore the occurrence.

      telemetry: [:default, {[:door, :opened], fn _m, _meta -> {:door, "The door opened."} end}]

  ## `:commands`, `:shadow`, `:topics`

  Names the device should pass on to the agent, registered with the running
  device through `c:SootGhost.Device.listen/4`:

    * a **command** becomes a `command` event with its payload and is
      acknowledged at once (`:ok`); the agent's answer, if any, goes out the
      way the agent chooses, not as the command's reply;
    * a desired **shadow** value becomes a `shadow` event and is accepted
      as-is, so it shows up as reported; give the agent the job of acting on
      it;
    * a message on a plain **topic** becomes a `topic` event.

  A command named, say, `ask` is how the backend talks to the agent: declare
  it on the backend, list it here, and whatever the operator sends arrives as
  an event.

  Registration needs the device running and is retried every few seconds
  until it succeeds, then refreshed every five minutes in case the device's
  processes were restarted.
  """

  use GenServer
  require Logger

  alias SootGhost.{Brain, Device, Inbox}

  @retry_ms 5_000
  @refresh_ms 300_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc false
  # The default translation of the device runtime's telemetry events.
  @spec default_events() :: [[atom()]]
  def default_events do
    [
      [:soot_device, :mqtt, :connect],
      [:soot_device, :mqtt, :disconnect],
      [:soot_device, :enrollment, :stop],
      [:soot_device, :contract, :refresh, :stop],
      [:soot_device, :pipeline, :drop],
      [:mobius_smarts, :finding, :raised],
      [:mobius_smarts, :finding, :escalated],
      [:mobius_smarts, :finding, :cleared],
      [:mobius_smarts, :health, :level_changed]
    ]
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    brain = Keyword.fetch!(opts, :brain)
    sources = opts[:sources] || []
    handler_id = {__MODULE__, self()}

    custom = attach(handler_id, sources[:telemetry], brain, opts[:hidden_streams] || [])

    listeners =
      for {kind, key} <- [command: :commands, shadow: :shadow, topic: :topics],
          name <- List.wrap(sources[key]),
          do: {kind, to_string(name)}

    state = %{
      brain: brain,
      device: Device.normalize(opts[:device]),
      handler_id: handler_id,
      custom: custom,
      pending: listeners,
      registered: []
    }

    if listeners != [], do: send(self(), :register)
    {:ok, state}
  end

  @impl true
  def handle_info(:register, %{device: nil} = state), do: {:noreply, state}

  def handle_info(:register, state) do
    {done, failed} = Enum.split_with(state.pending, &(register(state, &1) == :ok))
    if failed != [], do: Process.send_after(self(), :register, @retry_ms)

    if failed == [] and state.registered == [] and done != [],
      do: Process.send_after(self(), :refresh, @refresh_ms)

    {:noreply, %{state | pending: failed, registered: state.registered ++ done}}
  end

  def handle_info(:refresh, state) do
    Enum.each(state.registered, &register(state, &1))
    Process.send_after(self(), :refresh, @refresh_ms)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: :telemetry.detach(state.handler_id)

  # ─── device listeners ────────────────────────────────────────────────

  defp register(%{device: {module, _arg} = device, brain: brain}, {kind, name}) do
    if Code.ensure_loaded?(module) and function_exported?(module, :listen, 4) do
      Device.call(device, :listen, [kind, name, listener(kind, name, brain)])
    else
      Logger.warning("SootGhost: #{inspect(module)} cannot listen for #{kind} #{name}")
      :ok
    end
  rescue
    _ -> {:error, :not_running}
  catch
    :exit, _ -> {:error, :not_running}
  end

  defp listener(:command, name, brain) do
    fn payload, _meta ->
      Brain.notify(
        brain,
        Inbox.event(:command, "The backend sent the command #{inspect(name)}.", data: payload)
      )

      :ok
    end
  end

  defp listener(:shadow, name, brain) do
    fn value, _meta ->
      Brain.notify(
        brain,
        Inbox.event(:shadow, "The backend wants #{name} to be:",
          data: value,
          key: {:shadow, name}
        )
      )

      :ok
    end
  end

  defp listener(:topic, name, brain) do
    fn payload, _meta ->
      Brain.notify(brain, Inbox.event(:topic, "A message arrived on #{name}.", data: payload))
      :ok
    end
  end

  # ─── telemetry ───────────────────────────────────────────────────────

  defp attach(_id, nil, _brain, _hidden), do: %{}
  defp attach(id, :default, brain, hidden), do: attach(id, [:default], brain, hidden)

  defp attach(id, specs, brain, hidden) when is_list(specs) do
    {events, custom} =
      Enum.reduce(specs, {[], %{}}, fn
        :default, {events, custom} ->
          {events ++ default_events(), custom}

        {event, fun}, {events, custom} when is_function(fun, 2) ->
          {events ++ [event], Map.put(custom, event, fun)}

        event, {events, custom} when is_list(event) ->
          {events ++ [event], custom}
      end)

    config = %{brain: brain, custom: custom, hidden: hidden}
    :ok = :telemetry.attach_many(id, Enum.uniq(events), &__MODULE__.handle_event/4, config)
    custom
  end

  @doc false
  def handle_event(event, measurements, metadata, %{brain: brain} = config) do
    result =
      case Map.fetch(config.custom, event) do
        {:ok, fun} -> fun.(measurements, metadata)
        :error -> translate(event, measurements, metadata, config.hidden)
      end

    case result do
      nil -> :ok
      {kind, text} -> Brain.notify(brain, Inbox.event(kind, text))
      {kind, text, opts} -> Brain.notify(brain, Inbox.event(kind, text, opts))
    end
  rescue
    # A raising handler is detached by :telemetry; never let that happen.
    exception ->
      Logger.warning("SootGhost: event #{inspect(event)}: #{Exception.message(exception)}")
  end

  @doc false
  def translate([:soot_device, :mqtt, :connect], _m, _meta, _hidden),
    do: {:mqtt, "MQTT connected to the broker.", key: :mqtt}

  def translate([:soot_device, :mqtt, :disconnect], _m, meta, _hidden),
    do: {:mqtt, "MQTT disconnected: #{short(meta[:reason])}.", key: :mqtt}

  def translate([:soot_device, :enrollment, :stop], _m, %{result: :ok}, _hidden),
    do: {:enrollment, "The device enrolled with the backend.", key: :enrollment}

  def translate([:soot_device, :enrollment, :stop], _m, %{result: {:ok, _}}, _hidden),
    do: {:enrollment, "The device enrolled with the backend.", key: :enrollment}

  def translate([:soot_device, :enrollment, :stop], _m, %{result: result}, _hidden),
    do: {:enrollment, "Enrollment failed: #{short(result)}.", key: :enrollment}

  def translate([:soot_device, :contract, :refresh, :stop], _m, %{result: :unchanged}, _hidden),
    do: nil

  def translate([:soot_device, :contract, :refresh, :stop], _m, %{result: :updated}, _hidden) do
    {:contract, "The backend published a new contract; your actions and topics may have changed.",
     key: :contract}
  end

  def translate([:soot_device, :contract, :refresh, :stop], _m, %{result: result}, _hidden),
    do: {:contract, "Fetching the contract failed: #{short(result)}.", key: :contract}

  def translate([:soot_device, :pipeline, :drop], m, %{stream: stream} = meta, hidden) do
    if to_string(stream) in hidden do
      nil
    else
      {:telemetry,
       "#{m[:rows]} telemetry rows of #{stream} were dropped: #{short(meta[:reason])}.",
       key: {:drop, stream}}
    end
  end

  def translate([:mobius_smarts, :finding, change], _m, %{finding: finding}, _hidden) do
    text =
      "Health finding #{change}: #{Map.get(finding, :message) || Map.get(finding, :kind)} " <>
        "(#{Map.get(finding, :metric)}, #{Map.get(finding, :severity)})."

    {:health, text, key: {:finding, Map.get(finding, :metric), Map.get(finding, :kind)}}
  end

  def translate(
        [:mobius_smarts, :health, :level_changed],
        _m,
        %{level: level, previous: previous},
        _hidden
      ),
      do: {:health, "Device health went from #{previous} to #{level}.", key: :health_level}

  def translate(event, measurements, _meta, _hidden) do
    {:event, Enum.join(event, "."), data: measurements, key: {:event, event}}
  end

  defp short(term), do: term |> SootGhost.Lua.Value.reason() |> SootGhost.Memory.clip(120)
end
