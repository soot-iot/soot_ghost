defmodule SootGhost.Hailo.Engine.Bodge do
  @moduledoc """
  `SootGhost.Hailo.Engine` on HailoRT GenAI, through
  [`bodge_hailo`](https://github.com/lawik/bodge_hailo).

  `bodge_hailo` is the firmware's dependency, not this library's: it is a NIF
  built against the HailoRT SDK of the target. On a host, or in a firmware
  without it, `load/2` returns `{:error, :bodge_hailo_not_available}`.

  HailoRT 5.3.0 rejects the very first LLM create after boot ("Failed to
  de-serialize LLM_Create_Request"); the immediate retry succeeds, so `load/2`
  tries twice.
  """

  @behaviour SootGhost.Hailo.Engine

  @compile {:no_warn_undefined, [BodgeHailo.LLM]}

  require Logger

  @doc "Whether `bodge_hailo` is part of this build."
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(BodgeHailo.LLM)

  @impl true
  def load(path, opts) do
    if available?() do
      load_opts = Keyword.take(opts, [:lora])

      case BodgeHailo.LLM.load(path, load_opts) do
        {:error, reason} ->
          Logger.warning(
            "SootGhost: first load of #{path} failed (#{inspect(reason)}), retrying once"
          )

          BodgeHailo.LLM.load(path, load_opts)

        ok ->
          ok
      end
    else
      {:error, :bodge_hailo_not_available}
    end
  end

  @impl true
  def unload(llm), do: BodgeHailo.LLM.unload(llm)

  @impl true
  def stream(llm, prompt, opts),
    do: BodgeHailo.LLM.stream(llm, prompt, Keyword.take(opts, [:timeout, :params]))

  @impl true
  def count_tokens(llm, text), do: BodgeHailo.LLM.count_tokens(llm, text)

  @impl true
  def context(llm), do: BodgeHailo.LLM.context(llm)
end
