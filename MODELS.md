# Models for the Hailo-10H

Checked 2026-12-14 against Hailo's GenAI model zoo
([MODELS.rst](https://github.com/hailo-ai/hailo_model_zoo_genai/blob/main/docs/MODELS.rst),
zoo v5.5.0) and the Hailo community forum. Speeds and sizes are Hailo's
published figures; none of it was measured here.

## The constraints

* **Hailo compiles the models.** There is no supported way to compile your
  own LLM to a HEF. Forum replies in 2026 say so plainly, the one community
  compiler has only been shown on a 25M-parameter toy, and nobody has
  published a working HEF of a real model. LoRA adapters are supported in
  principle, on Qwen2-1.5B only, and users report the recompile failing.
* **Every LLM HEF has a 2048-token context window**, fixed at compile time.
* **No constrained decoding.** HailoRT (5.5.0 included) has no JSON-schema or
  grammar-constrained output, so tool calls are whatever the model writes.
* The module has 8 GB; the largest HEFs need all of it.

## What is published

| Model | Params | HEF | HailoRT | Tokens/s | Format | Here |
| --- | --- | --- | --- | --- | --- | --- |
| **Qwen3-4B-Instruct-2507** | 4B | 4.2 GB | 5.5.0 | 2.1 | ChatML, Hermes tool calls | `"qwen3-4b"` |
| Gemma4-E2B-Instruct | ~2B effective | 3.1 GB | 5.5.0 | 5.5 | Gemma turns, own call syntax | not yet |
| Qwen3-1.7B-Instruct | 1.7B | 1.8 GB | 5.3.0 | 4.7 | ChatML, Hermes; hybrid thinking | `"qwen3-1.7b"` |
| Qwen2.5-1.5B-Instruct | 1.5B | 1.6 GB | 5.2.0 | 7.3 | ChatML, Hermes | `"qwen2.5-1.5b"` |
| Qwen2.5-Coder-1.5B-Instruct | 1.5B | 1.6 GB | 5.2.0 | 8.1 | ChatML, Hermes | `"qwen2.5-coder-1.5b"` |
| Qwen2-1.5B-Instruct | 1.5B | 1.6 GB | 5.2.0 | 8.0 | ChatML | — |
| Qwen2-1.5B-Instruct-Function-Calling-v1 | 1.5B | 3.0 GB | 5.3.0 | 7.0 | ChatML | — |
| DeepSeek-R1-Distill-Qwen-1.5B | 1.5B | 2.4 GB | 5.2.0 | 7.6 | reasoning, no tool format | — |
| Llama3.2-1B-Instruct | 1B | 1.8 GB | 5.3.0 | 9.8 | Llama 3 | — |

The HailoRT column is the release each HEF needs at least; Hailo's page
states it as "later than" the release before, and says some HEFs only work
with 5.5.0. The catalog (`SootGhost.Hailo.Models`) points the three small
Qwen models at the v5.3.0 zoo, the release `try_hailo` ran, and the 4B at
v5.5.0.

Not published for the Hailo-10H, though often asked about: Llama 3.2 3B
(added, then withdrawn after it came out badly from conversion), Hermes,
xLAM, FunctionGemma, Granite, SmolLM3, Phi-4-mini, Gemma 3/3n, LFM2, Qwen
3.5. The "Function-Calling-v1" Qwen2 is tuned on a video-game dataset
(gem-viggo); do not expect it to generalise.

## Inkling 2

It exists and it does not fit. Inkling 2 Mini (Thinking Machines Lab,
released 2026-11-20, Apache 2.0) is a mixture-of-experts model with 26.4B
parameters in total and 5.4B active per token, about 20 GB on disk, with 32 GB
of memory recommended. There is no smaller variant, its looped layers and
expert routing are not something Hailo's compiler handles, and nobody has
reported running it on a Hailo. Through `{:req_llm, ...}` at a provider that
hosts it, it is as usable here as any other model.

## What to run

1. **Qwen3-4B-Instruct-2507**, once the device runs HailoRT 5.5.0. The
   largest and most capable published model, same prompt format as now, no
   thinking mode to fight. The price is speed: at 2 tokens a second a wake
   with one tool call is a few minutes. No public report of its tool calling
   on the Hailo-10H exists yet; this ranking is by size and lineage.
2. **Qwen3-1.7B-Instruct** on HailoRT 5.3.0, today. It does call tools, in
   its own fashion; `SootGhost.Hailo.ChatML` reads what it writes. Hailo
   staff recommend sampling at temperature 0.7, top_p 0.8, top_k 20 rather
   than greedy (`params: :catalog`); `try_hailo` found that some HEFs reject
   explicit parameters, so the default is the HEF's own.
3. **Qwen2.5-1.5B-Instruct** or the Coder variant when speed matters more:
   three to four times faster than the 4B, and the only models with a public
   report of tool calling working (the Coder is what Hailo's own agent
   example uses).

Gemma4-E2B is the interesting one not supported here yet: faster than the 4B
and newer than the Qwen models, but it needs its own prompt template and call
syntax, and neither has been verified against the HEF.

## Getting to HailoRT 5.5.0

The device stack is at 5.3.0 today (`nbpr_hailo10`, `bodge_hailo`). 5.5.0
adds the 4B and Gemma HEFs and one API of interest, `set_chat_template_kwargs`
(probably the way to switch Qwen3's thinking off properly). Already in 5.3.0
and not yet used by `bodge_hailo`: native tool definitions on `generate`, the
HEF's own `prompt_template()`, and `save_context` / `load_context`. The last
would let the system prompt and tool schemas (a third of every prompt) be
evaluated once and restored per wake, which is what Hailo's own agent example
does and the most obvious way to make wakes faster.

## Hosted models

Anything `req_llm` supports. A small, fast, tool-capable model is the right
size for this job; the agent's turns are short.

```elixir
provider: {:req_llm, "anthropic:claude-haiku-5-5", api_key: System.fetch_env!("ANTHROPIC_API_KEY")}
```
