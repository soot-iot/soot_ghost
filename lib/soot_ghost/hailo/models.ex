defmodule SootGhost.Hailo.Models do
  @moduledoc """
  The LLMs Hailo publishes for the Hailo-10H that this library can drive.

  Hailo compiles the models; there is no supported way to compile your own
  (see MODELS.md for what was checked and when). Every published LLM HEF has a
  2048-token context window, fixed at compile time.

  Only models with a ChatML prompt format and Hermes-style `<tool_call>`
  calling are listed as usable, because that is the one template implemented
  (`SootGhost.Hailo.ChatML`). The others Hailo publishes are in MODELS.md.

      iex> SootGhost.Hailo.Models.get("qwen3-4b").min_hailort
      "5.5.0"

      SootGhost.Hailo.Models.fetch("qwen3-1.7b")   # on the device: download to /data
  """

  @compile {:no_warn_undefined, [BodgeHailo.Models]}

  @base "https://dev-public.hailo.ai"

  @type t :: %{
          id: String.t(),
          hef: String.t(),
          zoo_version: String.t(),
          min_hailort: String.t(),
          size_gb: float(),
          tokens_per_second: float(),
          context_window: pos_integer(),
          thinking: :none | :hybrid,
          params: map() | nil,
          note: String.t()
        }

  # Sizes and speeds are Hailo's published figures (model zoo GenAI v5.5.0).
  @models [
    %{
      id: "qwen3-4b",
      hef: "Qwen3-4B-Instruct-2507.hef",
      zoo_version: "v5.5.0",
      min_hailort: "5.5.0",
      size_gb: 4.2,
      tokens_per_second: 2.07,
      context_window: 2048,
      thinking: :none,
      params: %{temperature: 0.7, top_p: 0.8, top_k: 20},
      note:
        "The largest LLM Hailo publishes and the best bet for tool use and reasoning. " <>
          "Needs HailoRT 5.5.0 and the 8 GB module; about 2 tokens/s, so a wake takes minutes."
    },
    %{
      id: "qwen3-1.7b",
      hef: "Qwen3-1.7B-Instruct.hef",
      zoo_version: "v5.3.0",
      min_hailort: "5.3.0",
      size_gb: 1.79,
      tokens_per_second: 4.72,
      context_window: 2048,
      thinking: :hybrid,
      params: %{temperature: 0.7, top_p: 0.8, top_k: 20},
      note:
        "What try_hailo ran. Works on HailoRT 5.3.0. Calls tools, but drops the opening " <>
          "<tool_call> tag and sometimes answers blank; the backend repairs both."
    },
    %{
      id: "qwen2.5-1.5b",
      hef: "Qwen2.5-1.5B-Instruct.hef",
      zoo_version: "v5.3.0",
      min_hailort: "5.2.0",
      size_gb: 1.64,
      tokens_per_second: 7.32,
      context_window: 2048,
      thinking: :none,
      params: nil,
      note: "The fast fallback, and the only model with a public report of tool calling working."
    },
    %{
      id: "qwen2.5-coder-1.5b",
      hef: "Qwen2.5-Coder-1.5B-Instruct.hef",
      zoo_version: "v5.3.0",
      min_hailort: "5.2.0",
      size_gb: 1.64,
      tokens_per_second: 8.13,
      context_window: 2048,
      thinking: :none,
      params: nil,
      note:
        "The model Hailo's own tool-calling example uses; may write better Lua than the plain 1.5B."
    }
  ]

  @doc "The usable models, most capable first."
  @spec list() :: [t()]
  def list, do: @models

  @doc "A model by catalog id, or nil."
  @spec get(String.t()) :: t() | nil
  def get(id), do: Enum.find(@models, &(&1.id == id))

  @doc """
  Where Hailo serves the model's HEF. A HEF is compiled for a HailoRT release
  line; `zoo_version` in the catalog is the one each entry was checked
  against, and `version:` overrides it (`"v5.5.0"` once the device runs
  HailoRT 5.5.0).
  """
  @spec url(t() | String.t(), keyword()) :: String.t()
  def url(model, opts \\ [])

  def url(%{hef: hef, zoo_version: version}, opts),
    do: "#{@base}/#{opts[:version] || version}/blob/#{hef}"

  def url(id, opts) when is_binary(id), do: id |> get!() |> url(opts)

  @doc """
  Where the model's HEF is, or would be, on the device: `dir` (default
  `bodge_hailo`'s model directory, `/data/bodge_hailo/models`) plus its file
  name.
  """
  @spec path(t() | String.t(), String.t() | nil) :: String.t()
  def path(model, dir \\ nil)
  def path(%{hef: hef}, dir), do: Path.join(dir || default_dir(), hef)
  def path(id, dir) when is_binary(id), do: id |> get!() |> path(dir)

  @doc """
  Downloads the model's HEF onto the device unless it is already there
  (`BodgeHailo.Models.download/2`; 1.6 to 4.2 GB). Returns `{:ok, path}`.
  """
  @spec fetch(t() | String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def fetch(model, opts \\ [])
  def fetch(id, opts) when is_binary(id), do: id |> get!() |> fetch(opts)

  def fetch(%{} = model, opts) do
    if Code.ensure_loaded?(BodgeHailo.Models),
      do: BodgeHailo.Models.download(url(model, opts), Keyword.delete(opts, :version)),
      else: {:error, :bodge_hailo_not_available}
  end

  defp get!(id) do
    get(id) ||
      raise ArgumentError,
            "unknown Hailo model #{inspect(id)}; known: #{Enum.map_join(@models, ", ", & &1.id)}"
  end

  defp default_dir do
    if Code.ensure_loaded?(BodgeHailo.Models),
      do: BodgeHailo.Models.dir(),
      else: "/data/bodge_hailo/models"
  end
end
