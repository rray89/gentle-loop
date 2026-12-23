# Gentle Loop local plan CLI

Use this skill for local plan edits from today through this Sunday, inclusive,
in the plan's time zone. A week runs Monday through Sunday, so on Sunday only
that date is available. A write requires the user's confirmation.

1. Use the CLI inside the bundle whose calendar you are planning. For the
   founder edition that is
   `"<Gentle Loop Founder.app>/Contents/MacOS/GentleLoopPlanCLI"`; a CLI built
   with `swift build --product GentleLoopPlanCLI` plans only the standard
   edition's calendar. First run `"$CLI" where --json` and check that `edition`
   is the one the user means (`founder` for the founder bundle) and
   `dataFolder` is its data folder. `where` opens nothing. Stop if `where`
   fails or either field differs. Use this same `"$CLI"` for every command
   below, including `apply`. Then run `"$CLI" inspect --date YYYY-MM-DD --json` for the
   target date. Use that date's effective Workday and saved blocks to choose an
   available time.
2. Write one JSON `PlanChangeRequest` file and run
   `"$CLI" propose --request request.json --json`.
3. Present the CLI's complete JSON summary unchanged in conversation. Explicitly
   name the date, base revision, operation, affected block before/after values,
   counts, constraints, proposal ID, and hash.
4. Ask for explicit confirmation. Do not treat silence, a prior approval, or an
   ambiguous response as confirmation.
5. Only after a clear in-conversation confirmation, run `apply` with that exact
   proposal ID, hash, and `--confirmation acknowledged`. If it is stale or
   rejected, re-inspect before making a new proposal for an eligible date and
   time. Discard the rejected proposal and leave the plan files untouched.
   Repeat inspect through apply for each block, including when changes span
   multiple days.

The CLI supports inspect and confirmed create, edit, and move. Apply checks the
stored proposal's date against the current window. Yesterday and next Monday
return `unsupported_date` when outside that window. Blocks that have already
started are read-only (`past_time_read_only`). Preserve their saved history.
One exception: `edit` may change only the end of the Focus in progress (same
start, kind, note and start policy). The new end must be after now, and no
later than the next block's start or the workday's end. Later blocks are never
pushed. Ending earlier leaves a gap.
A changed revision or Workday can invalidate a proposal (`stale_proposal`).

Batch confirmation, delete, Workday changes, templates, other weeks, MCP,
reminders, and real-time Focus/Rest actions are outside this capability.
