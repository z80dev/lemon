# LemonRuntime

`lemon_runtime` is the consolidated OTP application for Lemon's product runtime
subsystems:

- `LemonBrowser` — local and remote browser driver
- `LemonMedia` — media jobs and Google auth
- `LemonLsp` — language-server driver
- `LemonOmp` — external `omp` delegate sessions
- `LemonSkills` & `LemonMCP` — skill registry, learning, and MCP client library
- `CodingAgent` — native sessions, coding tools, subagents, and execution nodes
- `LemonGateway` — opt-in SMS, voice, and webhook ingress
- `LemonRouter` — conversation routing, run execution, and delivery intents
- `LemonChannels` — messaging adapters, rendering, and delivery outbox
- `LemonAutomation` — cron, goals, kanban dispatch, and synthesis
- `LemonControlPlane` — authenticated HTTP/WebSocket operator API, node gateway, and A2A edge

Subsystem guides and READMEs live under [`docs/`](docs/).
