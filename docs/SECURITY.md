# Security and data rules

The code is public. People's data is not.

## Never publish real data

- Real schedules, history, insights and block names stay on the Mac they came from. So do
  the app's data folders, backups, History exports and saved diagnostics. This covers the
  maintainer's data as much as anyone else's.
- Never put them in a commit, issue, pull request, log or screenshot, or upload them from
  CI. Deleting them later does not take them back.
- Use invented data in tests, examples and screenshots. Read a log or diagnostics file
  before you share it, and look closely at every picture.
- If real data is already in the repository, tell the maintainer privately. Do not describe
  it in public, and do not rewrite the history yourself.

`.gitignore` blocks the usual data file names. It is a backstop, not a check: still read the
diff before pushing.

## Keep the person's data safe

- Normal launches open the person's real schedule. Test write flows only on a disposable
  folder or a fixture mode such as `./script/build_and_run.sh schedule-preview`.
- A new build must read data written by earlier builds. Say so in the pull request when a
  change affects a stored format.

## Report a security problem

Open an issue that says you found one, without the details or any personal data. The
maintainer will arrange a private way to send the rest.
