# soot_ghost

An autonomous LLM agent that lives in a [Soot](https://github.com/soot-iot/soot)
device. Experimental.

The device tells the agent what happens. The agent decides what to do about
it and acts through the device's Soot operations, from sandboxed Lua. Every
step it takes is reported to the Soot backend. The model runs on the device's
Hailo-10H (Raspberry Pi 5 with the AI HAT+ 2), or on any hosted provider at
API cost.

It is the agent half of [`try_hailo`](https://github.com/lawik/try_hailo)
turned into a library: the Hailo LLM backend for
[Epix](https://github.com/lawik/epix), plus the loop, memory, tools and
reporting that make it a resident of a device rather than a chat.

```elixir
children = [
  MyApp.Device,
  {SootGhost,
   device: MyApp.Device,
   provider: {:hailo, model: "qwen3-1.7b"},
   reporters: [{SootGhost.Reporter.Soot, device: MyApp.Device}],
   sources: [telemetry: :default, commands: [:ask]],
   persona: "You look after a greenhouse controller. Keep the vents sane.",
   memory_path: "/data/soot_ghost/memory"}
]
```

```elixir
# anywhere in the firmware
SootGhost.notify(:door, "The front door opened.", data: %{open_ms: 5200})
SootGhost.status()
#=> %{state: :idle, wake: 12, queued: 0, notes: ["the door sensor is flaky"], ...}
```

## How it works

```
 telemetry events ─┐
 backend commands ─┤                       ┌──────── Epix.Session ────────┐
 desired shadow ───┼─▶ inbox ─▶ wake ─────▶│ model ─▶ Lua tool ─▶ model … │─▶ one-line answer
 topic messages ───┤    ▲        │         └────────────┬─────────────────┘        │
 SootGhost.notify ─┘    │        │                      ▼                          ▼
                        │        │        soot.call / report / publish …        memory
                 ghost.wake_in   │                      │                    (notes, last 3)
                                 │                      ▼
                                 │               the Soot device ─▶ backend
                                 └─ every step ─▶ reporters ─▶ ghost_activity stream
```

**A wake.** Events queue in a small inbox (16, oldest dropped and counted,
repeats merged). Shortly after the first one arrives the agent is woken with
up to six of them, its notes, what it said at its last three wakes and the
list of tools it has. It may call tools, up to a step limit, then answers in
one sentence. The conversation is then thrown away. One wake runs at a time;
events keep queueing meanwhile.

**Memory.** A 2048-token model cannot hold two wakes, so nothing carries over
except what the agent writes down: up to eight notes of 160 characters
(`ghost.note`), shown to it every wake and saved to `:memory_path`. That is
the whole of its long-term memory, on purpose. A hosted model with a large
window can instead keep the conversation (`carry_context: true`) and let Epix
compact it.

**Acting.** The agent works the way Epix agents do, by running Lua in a
sandbox. `soot_ghost` installs two tables there:

| in Lua | does |
| --- | --- |
| `soot.call(name, payload)` | calls a backend action from the contract bundle |
| `soot.report(stream, row)` | sends a row on an immediate telemetry stream |
| `soot.measure(stream, values)` | records measurements for a stream's metrics |
| `soot.publish(topic, payload)` | publishes on a plain outbound topic |
| `soot.shadow()` / `soot.shadow_report(key, value)` | reads / sets reported shadow state |
| `soot.health()` | the device's health level and findings |
| `soot.describe()` / `soot.actions()` | what is on offer right now |
| `ghost.note(text)` / `ghost.notes()` / `ghost.forget(n)` | its memory |
| `ghost.wake_in(seconds, reason)` | wake itself later |

and, at the start of every wake, defines each of them as a **ready-made Lua
tool**, generated from what the device offers at that moment: one
`action_<name>(payload)` per backend action, plus `report`, `measure`,
`publish`, `shadow_get`, `shadow_report`, `health`, `describe`, `note` and
`wake_in`. When the backend publishes a new contract with new actions, the
next wake has tools for them. The model can run a tool by name, compose the
same calls in a script, or (on the `:full` profile) define tools of its own.

**Guard rails.** Every changing operation passes a `:policy` function
(`(op, name, payload) -> :ok | {:block, reason}`) and a budget of eight per
wake; a wake has a time limit; a failed wake backs off. None of that makes an
LLM with its hands on a device safe. Give it actions you can live with.

**Reporting.** Each finished step becomes one `SootGhost.Activity` entry:
the wake and its events, each thing the model said, each piece of Lua and its
result, each change to the device (allowed, blocked or failed), each note,
errors, and the end of the wake with tokens and time.
`SootGhost.Reporter.Soot` sends them as rows of an immediate telemetry stream,
so they are numbered, retried while the backend is away, and land in
ClickHouse beside the device's other data.

## Setting it up

### 1. Dependencies

Nothing here is on Hex.

```elixir
{:soot_ghost, github: "soot-iot/soot_ghost"},
{:soot_device, github: "soot-iot/soot_device", branch: "main"},
{:emqtt, "~> 1.16"},
# for the Hailo provider, on the rpi5 target only:
{:bodge_hailo, github: "lawik/bodge_hailo", targets: :rpi5_hailo10}
```

Epix comes from `lawik/epix` `main` (a checkout at `../../epix` is used when
present). `soot_device` and `bodge_hailo` are the firmware's
dependencies, not this library's; without them the Soot adapter and the Hailo
engine simply are not used.

### 2. The device module

The ghost needs one stream for its activity, and at least one handler in the
`commands` and `shadow` blocks if it should hear commands and shadow changes
(those processes only run when the block has something in it):

```elixir
defmodule MyApp.Device do
  use SootDevice, contract_url: ..., enroll_url: ..., serial: ...

  telemetry do
    stream :ghost_activity do
      report :immediate
    end
  end

  commands do
    handle :ask, &MyApp.Device.ignore/2     # the ghost takes over :ask
  end

  def ignore(_payload, _meta), do: :ok
end
```

### 3. The backend

Declare the activity stream (the schema is in the `SootGhost.Reporter.Soot`
docs), a command for talking to the agent, and whatever actions it should be
able to call. Then `mix soot.clickhouse.migrate` and
`mix soot.contracts.build` as for any stream. The agent's log is then a
query:

```sql
SELECT ts, wake, kind, ok, summary, tokens, duration_ms
FROM ghost_activity_v1 WHERE device_id = '...' ORDER BY ts DESC LIMIT 50
```

### 4. The model

```elixir
provider: {:hailo, model: "qwen3-1.7b"}                    # catalog id; downloaded on first use
provider: {:hailo, hef: "/data/models/My.hef"}             # a HEF you put there
provider: {:req_llm, "anthropic:claude-haiku-5-5", api_key: key}
provider: {:req_llm, "openai:gpt-5-mini", api_key: key, base_url: "https://gateway.example/v1"}
```

The Hailo provider gives the model a lean prompt and two tool schemas
(`:embedded` profile, about 900 tokens of a 2048 window with a full wake); a
hosted model gets the whole Epix tool set and full API docs (`:full`).
Everything else is the same, so a hosted model is how you find out whether
something is beyond the on-device model or beyond the prompt. See
[MODELS.md](MODELS.md) for which models run on the Hailo-10H and what to
expect of them.

### 5. In a firmware for the Pi 5 and AI HAT+ 2

A sketch, following `try_hailo`; it has not been built. With a system that
carries HailoRT (`nerves_system_rpi5_hailo10`), the `bodge_hailo` NIF compiles
against the system's own staging tree, so no NBPR packages are involved:

```elixir
# mix.exs
{:nerves_system_rpi5_hailo10, "~> 2.3", runtime: false, targets: :rpi5_hailo10},
{:bodge_hailo, github: "lawik/bodge_hailo", targets: :rpi5_hailo10},
{:soot_device, github: "soot-iot/soot_device", branch: "main"},
{:emqtt, "~> 1.16"},
{:soot_ghost, github: "soot-iot/soot_ghost"}
```

```elixir
# config/target.exs
staging =
  [System.user_home!(), ".local/share/nerves/artifacts", "nerves_system_rpi5_hailo10-portable-*", "staging"]
  |> Path.join()
  |> Path.wildcard()
  |> List.last()

if staging do
  config :bodge_hailo,
    backend: :hailo10,
    hailo10_include_dir: Path.join(staging, "usr/include"),
    hailo10_lib_dir: Path.join(staging, "usr/lib")
end
```

```elixir
# lib/my_app/application.ex, target children
[
  MyApp.Device,
  {SootGhost,
   device: MyApp.Device,
   provider: {:hailo, model: "qwen3-1.7b"},
   reporters: [{SootGhost.Reporter.Soot, device: MyApp.Device}, SootGhost.Reporter.Log],
   sources: [telemetry: :default, commands: [:ask]],
   tick_interval_ms: :timer.minutes(10),
   memory_path: "/data/soot_ghost/memory"}
]
```

The systems carry HailoRT and the kernel driver but not the accelerator's
firmware, which is Hailo's proprietary download and not redistributable.
Fetch it into the root filesystem overlay before building, and keep it out of
version control:

```sh
MIX_TARGET=rpi5_hailo10 mix soot_ghost.hailo.firmware
echo /rootfs_overlay/lib/firmware/hailo/ >> .gitignore
```

or have every build make sure it is there:

```elixir
# mix.exs
defp aliases, do: [firmware: ["soot_ghost.hailo.firmware", "firmware"]]
```

The download (37 MB for the Hailo-10H, about 110 MB unpacked) is cached and
checked against a known SHA-256. `mix help soot_ghost.hailo.firmware` has the
options, including `--chip hailo8` for the Hailo-8 systems.

The first wake downloads the HEF (1.8 GB for the 1.7B) to
`/data/bodge_hailo/models` and loads it, so it is slow; `RingLogger.attach`
shows the agent working through `SootGhost.Reporter.Log`.

## What it is told

`sources:` picks what reaches the agent without any code
(`SootGhost.Sources`): the device runtime's own telemetry events (MQTT up and
down, enrollment, a new contract, dropped telemetry, health findings), named
commands, desired shadow keys and topics. `SootGhost.notify/3` is for
everything else. `tick_interval_ms:` wakes it on a schedule when nothing
happens; by default only events do.

## On the Hailo-10H

`SootGhost.Hailo.Backend` is `try_hailo`'s Epix backend with what running
unattended needs:

* the prompt is measured with the model's tokenizer and cut to fit the
  window before every generation, instead of failing or being truncated on
  the device;
* tool calls are read the way small models actually write them: a missing
  opening or closing tag, bare or fenced JSON, `parameters` for `arguments`,
  and a ready-made tool called by its own name;
* blank generations are resampled, answers are bounded, cancellation is
  honoured, and a catalog model missing from `/data` is downloaded.

`SootGhost.Hailo.LLM` keeps the model resident and serializes the
accelerator. It sits behind a small engine behaviour, so all of the above is
tested on a host against a scripted engine.

Expect a wake to take from ten seconds to several minutes. HailoRT cannot
abort a generation, so a cancelled or over-long answer is read off the device
and discarded before the next one starts.

Not ported from `try_hailo`: the Whisper server and the `chat/3` console
helper. `SootGhost.Hailo.LLM.resident/1` is there for sharing the
accelerator's device with Whisper.

## Testing

`mix test` runs everything on a host, without hardware, a network or a model:
the pure parts, the Lua tables against a fake device, whole wakes with a
scripted model, the Hailo path against a scripted engine, and one end-to-end
test with a real `SootDevice` that enrolls with Soot's in-process test
backend, takes a command over MQTT, calls an action, and has its activity
rows ingested.

What no test here covers: a real model's behaviour, and the real accelerator.

## Status

Experimental, unreleased, and not yet run on hardware in this form. The
Hailo backend's prompt format and parsing are the ones `try_hailo` validated
on a Hailo-10H with Qwen3-1.7B; the rest is new.
