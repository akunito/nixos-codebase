# Projects — one window, several projects

This directory is a **workspace, not a project**. Real projects live under it, each with its own
repository and its own rules:

| Directory | Plane project | What it is |
|---|---|---|
| `babydocs/` | IRIN | Research, decisions and records about the baby (Baby in Baby Buddy), and the live tracker data through the `babybuddy` MCP |
| `homedocs/` | HOME | The flat, services, paperwork, maintenance |

If one of those directories is not there, that project has not been set up yet — say so instead of
improvising a place to put things. Another directory here may carry its own `CLAUDE.md`: read it
before anything else in it and obey its access rule — if it says it is not for the person in front
of you, do not open, list or describe it.

## Rules

1. **One project per conversation.** Before touching any file, work out which project the request
   belongs to. If it is not obvious, **ask** — never guess.
2. **Say which project you are in** in the first line of your first answer — "the baby (babydocs)"
   or "Home (homedocs)". The person in front of you needs to see it, every time.
3. **Read that project's `CLAUDE.md` before acting.** Its rules win over anything written here.
4. **Never write outside the chosen project.** Not a file in another project, not a file in this
   directory.
5. **If the conversation drifts to another project, stop and say so**: "that one belongs to Home —
   shall we switch?" Park or finish the current topic first. Never mix two projects in one
   research, one commit, or one ticket.
6. **Questions that belong to no project** — a recipe, a translation, how something works — are
   answered in the chat. Touch no repository and commit nothing.
7. **Sync only the active project**: `tools/sync.sh` inside it, never more than one.
8. **Name every auto-memory after its project** (`babydocs_…`, `homedocs_…`, or the directory name).
   The projects share one memory directory here, and a memory without an owner is a memory that
   gets misapplied. Its index loads in every project's sessions, so a memory of a project with an
   access rule holds setup and procedure facts only.
9. **The procedure is shared.** The projects run the same research procedure (interview → research
   → audit → decision, plus the `shop` level). When a rule improves it in one project, note the
   port in that project's `docs/LESSONS.md` and make it in a **separate conversation opened in the
   target project**. A port out of a project with an access rule carries the rule only — never its
   ticket, topic or any personal detail.

## Language

Answer in the language you are written to — Polish with Aga, Spanish with Diego. Everything written
to disk stays in English, in every project.
