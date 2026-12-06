# AGENTS.md

- `scripts/test-connection.sh` is the whole gate: lint plus every mock-based regression suite. CI runs the same script.
- Do not run anything that drives real displays unless the user asks: the app, `swift run`, the executables in `Sources/{dispoff,vdprobe,uuprobe,uuwatch,audioprobe}`, `--real-displays`, or ColorSync `apply`/`rollback`. Private CoreGraphics calls can black out screens or crash WindowServer.
- Keep existing Chinese UI copy and comments unless the task changes them; don't reformat code you aren't changing.
- Never copy code from GPL/AGPL projects.
