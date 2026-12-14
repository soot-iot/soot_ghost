defmodule SootGhost.Hailo.Engine do
  @moduledoc """
  The few things `SootGhost.Hailo.LLM` needs from an on-device LLM runtime.

  `SootGhost.Hailo.Engine.Bodge` is the real one (HailoRT GenAI through
  `bodge_hailo`). The seam exists so the whole Hailo path (prompt rendering,
  fitting the context window, parsing tool calls, retries, token accounting)
  runs in host tests against a scripted engine.
  """

  @type handle :: term()

  @doc "Puts the model at `path` on the accelerator."
  @callback load(path :: String.t(), opts :: keyword()) :: {:ok, handle()} | {:error, term()}

  @doc "Releases the accelerator."
  @callback unload(handle()) :: :ok

  @doc """
  Generates from `prompt` on a blank device context, as a lazy enumerable of
  token strings. Options: `:timeout` (per token, ms) and `:params` (sampling).
  May raise on a device failure.
  """
  @callback stream(handle(), prompt :: String.t(), opts :: keyword()) :: Enumerable.t()

  @doc "The token count of `text` under the model's tokenizer."
  @callback count_tokens(handle(), text :: String.t()) ::
              {:ok, non_neg_integer()} | {:error, term()}

  @doc "The model's context budget."
  @callback context(handle()) ::
              {:ok, %{used: non_neg_integer(), capacity: pos_integer(), remaining: integer()}}
              | {:error, term()}
end
