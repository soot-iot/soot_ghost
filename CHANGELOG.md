# Changelog

## v0.1.0 — Unreleased

First version. An autonomous LLM agent for Soot devices, ported from the
agent half of `try_hailo`.

* `SootGhost`: a supervisor with the agent loop (`SootGhost.Brain`), a
  bounded event inbox, a small note-based memory, and event sources for the
  device runtime's telemetry events, backend commands, desired shadow values
  and topic messages.
* The device's Soot operations in the agent's Lua sandbox (`soot.*`,
  `ghost.*`), and as ready-made Lua tools generated from the contract bundle
  at every wake. A policy function and a per-wake limit guard every changing
  operation.
* Every step the agent takes reported as `SootGhost.Activity` entries;
  `SootGhost.Reporter.Soot` sends them to the backend as rows of an immediate
  telemetry stream.
* Providers: the device's Hailo-10H (`SootGhost.Hailo.Backend`, with a model
  catalog) or any `req_llm` provider.
* `mix soot_ghost.hailo.firmware`: fetches Hailo's accelerator firmware into
  the firmware project's root filesystem overlay, since the Hailo systems do
  not carry it.
