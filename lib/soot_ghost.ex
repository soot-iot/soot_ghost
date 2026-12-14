defmodule SootGhost do
  @moduledoc """
  An autonomous LLM agent that lives in a Soot device.

  The agent is told what happens on the device, decides what to do about it,
  acts through the device's Soot operations from sandboxed Lua, and everything
  it does is reported to the Soot backend. See the README for the whole
  picture; in short:

      children = [
        MyApp.Device,
        {SootGhost,
         device: MyApp.Device,
         provider: {:hailo, model: "qwen3-1.7b"},
         reporters: [{SootGhost.Reporter.Soot, device: MyApp.Device}],
         sources: [telemetry: :default, commands: [:ask]],
         persona: "You look after a greenhouse controller. Keep the vents sane."}
      ]

  and from anywhere in the application:

      SootGhost.notify(:door, "The front door opened.", data: %{open_ms: 5200})

  ## Options

  `:provider` (required, see `SootGhost.Provider`), `:device`
  (`SootGhost.Device`), `:reporters` (`SootGhost.Reporter`), `:sources`
  (`SootGhost.Sources`), `:name` (the process name of this ghost, default
  `SootGhost`), `:device_name` (what the device is called in the prompt), and
  every option of `SootGhost.Brain`.

  ## The processes

      SootGhost (supervisor, rest_for_one)
      ├─ the provider's processes   (Hailo: the resident model)
      ├─ SootGhost.Brain            (owns the Epix session and the reporter)
      └─ SootGhost.Sources          (telemetry handlers, device listeners)
  """

  use Supervisor

  alias SootGhost.{Brain, Inbox, Provider, Sources}

  @type ghost :: atom()

  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: supervisor_name(opts[:name] || __MODULE__))
  end

  def child_spec(opts) do
    %{id: opts[:name] || __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @impl true
  def init(opts) do
    ghost = opts[:name] || __MODULE__
    provider = Provider.resolve(opts[:provider])

    brain_opts =
      opts
      |> Keyword.drop([:name, :provider, :sources, :device_name])
      |> Keyword.put(:brain_name, ghost)
      |> Keyword.put(:name, opts[:device_name])
      |> Keyword.put(:session, Keyword.merge(provider.session, opts[:session] || []))
      |> Keyword.put_new(:profile, provider.profile)
      |> Keyword.update(:reporters, [], &with_model(&1, provider.model_name))

    children =
      provider.children ++
        [
          {Brain, brain_opts},
          {Sources,
           brain: ghost,
           device: opts[:device],
           sources: opts[:sources],
           hidden_streams: Keyword.get(opts, :hidden_streams, ["ghost_activity"])}
        ]

    # The agent may fail in ways nobody predicted; let it restart a few times
    # without taking the device's supervision tree with it.
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 5, max_seconds: 300)
  end

  # The Soot reporter sends the model's name with every row unless told one.
  defp with_model(reporters, model_name) do
    Enum.map(SootGhost.Reporter.normalize(reporters), fn
      {SootGhost.Reporter.Soot, arg} when is_list(arg) ->
        {SootGhost.Reporter.Soot, Keyword.put_new(arg, :model, model_name)}

      other ->
        other
    end)
  end

  defp supervisor_name(ghost), do: Module.concat(ghost, Supervisor)

  @doc """
  Tell the agent something happened.

  `kind` is a short word for the sort of thing (`:door`, `"battery"`), `text`
  one line saying what. Options: `:data` (detail, shown as JSON after the
  text), `:key` (events with the same key waiting in the inbox are merged and
  counted, for things that repeat), `:at`, and `:ghost` (which ghost, default
  `SootGhost`).

  Returns at once; the agent gets to it when it next wakes.
  """
  @spec notify(atom() | String.t(), String.t(), keyword()) :: :ok
  def notify(kind, text, opts \\ []) when is_binary(text) do
    {ghost, opts} = Keyword.pop(opts, :ghost, __MODULE__)
    Brain.notify(ghost, Inbox.event(kind, text, opts))
  end

  @doc """
  What the agent is doing: `%{state: :idle | :thinking, wake:, queued:,
  notes:, outcomes:, last:}`.
  """
  @spec status(ghost()) :: map()
  def status(ghost \\ __MODULE__), do: Brain.status(ghost)

  @doc "Give the agent a note, as if it had written it itself."
  @spec note(String.t(), ghost()) :: :ok
  def note(text, ghost \\ __MODULE__), do: Brain.note(ghost, text)

  @doc "Wait until the agent has nothing left to do (for tests and the console)."
  @spec settle(ghost(), timeout()) :: :ok | {:error, :timeout}
  def settle(ghost \\ __MODULE__, timeout \\ 5_000), do: Brain.settle(ghost, timeout)
end
