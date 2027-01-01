---
trigger: always_on
description: How to use the approved sayless design in design/, and how to treat private data
---

# sayless design

This project has a final interface design in `design/`, at the project root, and a plan in `docs/BUILD-PLAN.md`.

- Read `design/SPEC.md` before you change anything the user sees or any keyboard handling. It overrides `design/original-brief.md`.
- Take colors, sizes and timings from `design/tokens.json` and `design/SaylessDesign.swift`. Take exact positions from `design/measurements/`. Do not estimate them from pictures.
- To see how something moves or responds, open `design/prototype/index.html`, or read `design/prototype/source/`. `AppLive.dc.html` holds the HUD and menu.
- After each visual change, take a 2x picture and compare it with the matching file in `design/pieces/` or `design/screens/`. Fix differences before you move on.
- The prototype is a reference. Build the interface in native Swift. Do not embed the web page.
- The old interface code can be replaced. The capture, cropping, decoding, training and evaluation code must keep giving the same results.
- Do not redesign, reword or add interface elements. If the design does not cover something, use the suggestion in "Not designed yet" and say so.
- Do not edit files in `design/`.

# Private data

- This repo is public. Never commit or push recordings, clips, checkpoints, transcripts of the user's drafts, or `reserved_hashes.json`.
- Never open, print or list the sealed test sentences. Compare hashes only.
- Never delete or overwrite the user's existing files in `~/local-models/sayless-local`. The app may update `config.json` and files it made itself. Everything else goes in new folders.
- Do not push, publish or upload anything unless Vivek asks for it in chat.
