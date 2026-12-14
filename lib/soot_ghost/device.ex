defmodule SootGhost.Device do
  @moduledoc """
  What the agent can do to, and read from, the device it lives in.

  This is the whole surface the agent's Lua reaches (`SootGhost.Lua.SootApi`),
  as a behaviour so the agent can run against a real Soot device
  (`SootGhost.Device.Soot`), a fake in tests, or something else entirely.

  A device is given to the ghost as `{module, arg}`; every callback receives
  `arg` first. A bare module that `use`s `SootDevice` is shorthand for
  `{SootGhost.Device.Soot, module}`.

  ## The operations

  | callback | Soot |
  | --- | --- |
  | `describe/1` | what the contract bundle and the device module offer right now |
  | `call_action/4` | an action the backend serves over MQTT (`SootDevice.call_action/4`) |
  | `report/3` | a row on an immediate telemetry stream (`SootDevice.report/3`) |
  | `measure/3` | measurements for a stream's Mobius metrics (`SootDevice.measure/3`) |
  | `publish/3` | a payload on a plain outbound topic (`SootDevice.publish/4`) |
  | `shadow/1` | the device's reported shadow state |
  | `shadow_report/3` | set one reported shadow attribute |
  | `health/1` | MobiusSmarts' view of the device (`SootDevice.health/1`) |
  | `listen/4` | be told about a command, a desired shadow key or a topic message |

  Results are passed to the model as JSON, so return plain data where you can;
  `SootGhost.Lua.Value.plain/1` flattens the rest.
  """

  @type t :: {module(), term()}

  @type description :: %{
          optional(:name) => String.t(),
          actions: [%{required(:name) => String.t(), optional(:reply) => boolean()}],
          streams: [%{name: String.t(), mode: :immediate | :batch}],
          topics: [%{name: String.t(), direction: atom()}],
          shadow: %{desired: [String.t()], reported: [String.t()]} | nil,
          commands: [String.t()]
        }

  @callback describe(arg :: term()) :: description()
  @callback call_action(arg :: term(), name :: String.t(), payload :: term(), opts :: keyword()) ::
              :ok | {:ok, term()} | {:error, term()}
  @callback report(arg :: term(), stream :: String.t(), row :: map()) ::
              {:ok, term()} | :ok | {:error, term()}
  @callback measure(arg :: term(), stream :: String.t(), measurements :: map()) ::
              :ok | {:error, term()}
  @callback publish(arg :: term(), topic :: String.t(), payload :: term()) ::
              :ok | {:error, term()}
  @callback shadow(arg :: term()) :: {:ok, map()} | {:error, term()}
  @callback shadow_report(arg :: term(), key :: String.t(), value :: term()) ::
              {:ok, map()} | :ok | {:error, term()}
  @callback health(arg :: term()) :: {:ok, map()} | {:error, term()}

  @doc """
  Have `fun` called when something arrives for the device: `kind` is
  `:command`, `:shadow` (a desired key) or `:topic`, `name` which one. `fun`
  takes `(payload_or_value, meta)` and its return value is the handler's, so
  for a command it decides the reply.

  Registration may fail while the device is still starting
  (`{:error, :not_running}`); `SootGhost.Sources` retries.
  """
  @callback listen(
              arg :: term(),
              kind :: :command | :shadow | :topic,
              name :: String.t(),
              (term(), map() -> term())
            ) :: :ok | {:error, term()}

  @optional_callbacks listen: 4

  @doc "Normalizes the `:device` option."
  @spec normalize(t() | module() | nil) :: t() | nil
  def normalize(nil), do: nil
  def normalize({module, arg}) when is_atom(module), do: {module, arg}

  def normalize(module) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :__soot_device_opts__, 0),
      do: {SootGhost.Device.Soot, module},
      else: {module, nil}
  end

  @doc false
  @spec call(t(), atom(), [term()]) :: term()
  def call({module, arg}, fun, args), do: apply(module, fun, [arg | args])

  @doc "An empty description, for a device that offers nothing (yet)."
  @spec empty_description() :: description()
  def empty_description, do: %{actions: [], streams: [], topics: [], shadow: nil, commands: []}
end
