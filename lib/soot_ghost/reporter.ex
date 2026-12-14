defmodule SootGhost.Reporter do
  @moduledoc """
  Where the agent's activity goes.

  A reporter receives every `SootGhost.Activity` entry, in order, and the
  agent's status when it changes. The ghost is given a list of them:

      reporters: [
        {SootGhost.Reporter.Soot, device: MyApp.Device},
        SootGhost.Reporter.Log
      ]

  `SootGhost.Reporter.Soot` is the one that reports to the backend. Write your
  own to drive an LED, a display or a test.

  Reporting never holds up the agent: entries are handed to a separate process
  (`SootGhost.Reporter.Server`), a reporter that raises or returns an error is
  logged and skipped for that entry, and when reporters cannot keep up the
  oldest undelivered entries are dropped.
  """

  @type status :: :idle | :thinking | :stopped

  @doc "Deliver one entry."
  @callback report(arg :: term(), SootGhost.Activity.t()) :: :ok | {:error, term()}

  @doc "The agent became idle or started thinking. Optional."
  @callback status(arg :: term(), status()) :: any()

  @optional_callbacks status: 2

  @type t :: {module(), term()}

  @doc "Normalizes the `:reporters` option: `{module, arg}` or a bare module."
  @spec normalize([t() | module()] | nil) :: [t()]
  def normalize(nil), do: []

  def normalize(reporters) when is_list(reporters) do
    Enum.map(reporters, fn
      {module, arg} when is_atom(module) -> {module, arg}
      module when is_atom(module) -> {module, []}
    end)
  end
end
