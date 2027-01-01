# sayless: final design

sayless is silent dictation for the Mac. You hold right shift and talk without sound, the camera reads your lips, and it types what you said. It lives in the menu bar and shows a small dark card while you use it.

This file says how the app should look and behave. It is the final design from Vivek. Where it disagrees with `original-brief.md`, **this file wins**.

## What is in this folder

| Path | Use it for |
|---|---|
| `SPEC.md` | Behavior, rules and wording |
| `prototype/index.html` | Open in a browser. Every screen works, offline. Hold the on-screen key, or click the screen once and use the real right shift |
| `prototype/source/*.dc.html` | The markup and logic of each screen, for reading rather than opening. `AppLive` holds the HUD, the menu and all the timing |
| `screens/*@2x.png` | Every full screen |
| `pieces/*@2x.png` | The card, bar, toasts and menu cut out with transparent corners, to compare with yours |
| `measurements/*.json` | Position, size, font and color of everything on each screen, in points |
| `tokens.json` | Colors, sizes and timings |
| `SaylessDesign.swift` | The same values and the logo as Swift. Not compiled yet |
| `assets/logo`, `assets/font` | App icon, menu bar icon, wordmark, and the Archivo font with its license. Bundle the font in the app |

The pictures use Inter where the Mac app should use SF Pro, so system-font text will be a point or two wider or narrower. Boxes, spacing and the Archivo text should match.

## What changed from the original brief

| The brief said | Now |
|---|---|
| Bottom-center pill | A card on the **right**, or on the left, or a bar at the bottom. Set in Settings |
| 12 second limit | No limit. A pause locks the sentence and recording carries on |
| Lip-motion graphic | The logo is the indicator. Its top is reading, its line is writing |
| Insert, Edit, Copy and ✕ buttons | Insert ↩, Edit R⇧ ×2 and a copy icon. Esc closes |
| Edit opens the text for retyping | Edit opens a field where you type **what to change**, such as "make it Friday" |
| Latency, confidence and Save Corrections shown in the HUD | None of these |
| Review, Direct insert, Copy only | "Let me check" or "Just type it" |
| LoRA Fast, LoRA Accurate, Standard | "Faster" (LoRA Fast) and "More accurate" (LoRA Accurate) |
| One long dropdown | Two tabs, Drafts and Settings |
| Badge or dot for problems | The whole logo turns hot pink |

The old interface can be replaced completely. Keep the parts under it that make dictation work: capture, cropping, decoding, training and evaluation. `docs/BUILD-PLAN.md` lists which is which.

## The logo

- Two parts: the top (a less-than sign) and the line under it. Use the exact paths in `SaylessDesign.swift` or `assets/logo`.
- Opacity shows what it is doing. **Never give one part a different color.** The only color change is the whole logo going hot pink when something needs the user.
- The menu bar shows the logo alone, never the wordmark. The wordmark appears in onboarding only.
- The name is always `sayless`, one lowercase word.

| State | Top | Line | Menu bar image |
|---|---|---|---|
| Loading | 35%, pulsing | 35%, pulsing | template |
| Ready | 100% | 100% | template |
| Reading you | follows the lips | 35% in the menu bar, 30% in the HUD | template |
| Writing | 35% in the menu bar, 30% in the HUD | fills left to right | template |
| Needs you | hot pink | hot pink | **not** a template, or macOS removes the pink |

While reading, drive the top's opacity from real mouth opening, between 36% and 100%. The prototype fakes this with a wave. With Reduce Motion on, hold it at 100%.

Hot pink is `#d1004e` on light backgrounds and `#ff2e6e` on dark ones. It means "something needs you". Quit uses the same pink.

## The HUD

The same dark surface (`#1f0a13`) in light and dark mode. Three shapes:

- **Tile**, 62 × 56: it is listening and has no words yet.
- **Card**, 288 wide: used on the left and right.
- **Bar**, 640 wide: used at the bottom.

**Where it sits.** Side card: 24 from the screen edge, top 88 below the menu bar, grows downward. Bar: centered, 48 above the bottom, grows upward. Measure from the screen's visible area so the Dock never covers it. Show it on the screen with the active window.

**Card, top to bottom.** Header 56 tall, then the words, 20 of space, a 1 pt divider, then the action rows.
- The logo (18) is in the header corner **on the side the card is on**. Left card: logo left. Right card: logo right.
- The opposite corner shows the timer (`0:04`) while recording, then the copy icon.
- Words are Archivo 500, 19/26, 244 wide. Each sentence is its own paragraph, 10 apart.
- Words taller than 330 scroll. While recording, keep the newest line in view and fade the top 52. In a draft, fade the bottom 40.

**Bar.** Logo left, words beside it at 20/27 running on as one paragraph, timer at the right while recording. Actions are one row under a divider: Insert, Edit, and the copy icon at the far right. Words taller than 216 scroll.

**Words change color, not place.** A guess is `#b5909e`, lowercase and unpunctuated. When the sentence locks it becomes white with capitals and punctuation.

**Motion.** Resize in 160 ms, ease-out. Nothing bounces.

### States

| State | What shows | Picture |
|---|---|---|
| Listening | Tile, top of the logo moving | `pieces/tile-listening` |
| Talking | Words so far and the timer | `pieces/card-right-talking` |
| Finishing | Same words, the logo's line fills | none, it lasts about 0.2 s |
| Draft ready | Insert ↩, Edit R⇧ ×2, copy icon | `pieces/card-right-draft`, `card-left-draft`, `bar-draft` |
| Editing | A text field, and Back esc | `pieces/card-right-edit`, `bar-edit` |
| Changed | The draft, with the new words highlighted for 2.6 s | `pieces/card-right-changed` |
| Toast | One short line for 1.5 s | `pieces/toast-inserted` |
| Can't see you | "Can't see your face", logo all hot pink | `pieces/toast-cant-see-you` |

## Keys

The key is right shift by default. Right option and right command are the alternatives. Left-hand keys never count.

| You do | It does |
|---|---|
| Press the key | Nothing shows for 170 ms, so typing capitals never flashes the HUD |
| Press another key while holding | Cancels silently. It was normal typing |
| Hold | Records for as long as you hold |
| Pause while holding | Locks that sentence. The prototype uses 750 ms; your notes say 500 to 700 |
| Let go | Finishes, then shows the draft, or types it if set to "Just type it" |
| Let go within 400 ms | Toast: "Didn't catch that" |
| Hold again while a draft is open | Adds to the same draft |
| Return, draft open | Types the draft into the active app. Toast: "Inserted" |
| Esc, draft open | Closes it without typing |
| Double-tap the key, draft open | Opens the edit field. Two releases within 420 ms, each tap under 170 ms |
| Single tap | Nothing |
| Double-tap with no draft | Edits the last thing it typed. Toast "Nothing to edit yet" if there is none |
| Return in the edit field | Applies the change and goes back to the draft. If the field is empty, just goes back |
| Esc in the edit field | Goes back without changing anything |
| Copy icon | Copies and closes. Toast: "Copied" |

It never sends a message. Inserting types text and nothing else.

### Three things that will break if missed

1. **Catch Return and Esc while a draft is open.** The other app still has focus, so a Return that slips through would send a half-written message. Swallow them only while a draft is open, and only with no other modifier held. This needs an active event tap, not a listen-only one. Turn the tap back on if macOS disables it.
2. **The HUD must not take focus.** Use a non-activating panel. The edit field needs typing, so let the panel become key without activating the app, and give focus back before inserting.
3. **Typed edits need a small text model on the Mac.** "Make it Friday" is an instruction, not replacement text. The prototype only fakes a few patterns, so do not port its `change()` function. Keep the model local, return the whole edited draft, and compare it with the old one to find the words to highlight.

Double-tapping with no draft has to replace text already in another app. Only do that when you can confirm the text before the cursor is still what sayless typed. Otherwise show "Nothing to edit yet".

## The menu

A 364 wide panel, 6 below the menu bar. Exact layout is in `measurements/20` to `26`.

- **Header:** logo, "Ready", and "hold R⇧" on the right, with the key the user chose.
- **Drafts:** the last three, each with its time and a copy icon. The icon becomes a tick for 1.4 s and the time reads "Copied". "All drafts" opens the full list with search, a count ("6 drafts, kept on this Mac") and Clear all. One plain list, no date groups.
- **Settings:** in this order.

| Row | Control |
|---|---|
| Show it on the | Left / Bottom / Right |
| When I let go | Let me check / Just type it |
| Model | Faster / More accurate |
| Hold to talk | Right shift ⇧, Right option ⌥, Right command ⌘ |
| Train on more data | Opens the sentence reader, or the training screen while training runs. The line under it reads "Read sentences, get fewer mistakes", or "Round 2 of 3, about 5 min left" (`24`). After a switch, a second row offers "Go back to the old one" (`26`) |
| Camera | Picks the camera |
| Open at login | On / Off |
| Permissions | "All allowed", or what is missing. Opens System Settings |
| Data folder | Show in Finder |
| Quit | Hot pink text |

While training runs, the header reads "Training, round 2 of 3". The top of the logo drops to 35% and its line fills with progress, here and in the menu bar (`24`). When training finishes, the header reads "Training finished" with a "See how it did" button, whichever tab is open (`25`). A hold still works as usual during training, and the logo shows the hold while it lasts.

When the camera is off, the header reads "Camera is off" with a hot pink "Turn it on" button, and the menu bar logo is hot pink.

## Onboarding

One 960 × 640 window, nine steps, shown on first launch. The step bar appears from step 3. Wording is in the pictures and `measurements`; use it exactly.

1. **Opener** (`01`). The logo flickers, then "Type without speaking." types itself.
2. **Hold to test** (`02`). Hold for 1.4 s and the logo's line fills. Then "That works." and Continue. Holding right option or command here picks that key instead. This tests only the key, before asking for the camera.
3. **Camera** (`03`). If it is refused, show `03b`, which moves on by itself once access is on.
4. **Typing** (`04`). Input Monitoring and Accessibility. Each row changes to "On" when granted.
5. **Get in frame** (`05`). Live camera with three checks. The gray figure stands in for the camera picture.
6. **First try** (`06`). Hold and say the line. **Show one key at a time:** right shift, then return once they let go.
7. **Pick a spot** (`07`). A looping demo. Left, Bottom or Right moves it and saves the setting.
8. **Teach it your style** (`08`). Optional. The reader (`08b` to `08d`): hold to say a sentence, let go, "Next ↩", and after the last one "Start training ↩". Skip, Redo and Finish later are always there.
9. **You're set** (`09`).

## Training

Opens from "Train on more data" in Settings, and from step 8 of onboarding. Same 960 × 640 window, no step bar. The logo works as it does everywhere else: its line fills as training goes.

| When | Screen | What the buttons do |
|---|---|---|
| Reading sentences | `08b`, `08c`, `08d` | Hold to say it, let go, Next ↩. Skip, Redo, Finish later. "Hold it for the whole sentence" if the take was too short |
| Fewer than 20 test sentences exist | `40` | "Read 20 now" opens the same reader for the missing test sentences. "Train without a score" goes straight to training |
| Training | `41` | "Carry on while it trains" closes the window and training keeps going. "Stop" goes to `46` |
| Clearly better | `42` | "Use the new one" is the main button |
| Better, but only just | `43` | "Keep the old one" is the main button |
| Same or worse | `44` | "Keep the old one" is the main button |
| Fewer than 20 test sentences | `45` | "Read 20 now" is the main button, then it is scored without training again |
| Stopped, crashed or the Mac restarted | `46` | "Carry on" resumes from the last finished round. "Start over" begins again. "Not now" closes |

Rules:

- **Nothing changes until the user chooses.** The old one stays in use during training and after it, and is never deleted. "Go back to the old one" undoes a switch.
- **Which result to show.** Count the words each one gets wrong on the same test sentences. *Better*: fewer wrong, by more than luck would explain. *Too close*: fewer wrong, but it could be luck. *Isn't better*: the same or more wrong. `docs/BUILD-PLAN.md` has the exact rule.
- **Only real numbers.** Time left comes from measured speed, so show "working out how long" until a few steps are done. Show the real count of recordings, rounds, words and sentences.
- If some recordings can't be used, the first step reads "Checked 145 recordings, skipped 3".
- If fewer than 20 test sentences are missing, use the real number: "Twelve more, for the test", "Read 12 now". On `45`, fill in the squares he has and say "8 of 20 test sentences" in place of "No test sentences yet".
- If it stopped before the first round finished, `46` reads "Nothing was saved yet. The one you use now hasn't changed." and the main button is "Start over".
- If it stopped for a reason the user can fix, such as a full disk, put that reason in the first sentence of `46`.

## Wording rules

- Never use "mouth" in the app. Say "talk silently" or "read your lips".
- Say "It needs to see your face" and "Teach it your style".
- Toasts: "Inserted", "Updated", "Copied", "Didn't catch that", "Nothing to edit yet", "Can't see your face".

## Not designed yet

Use the suggestion for now, and tell Vivek which ones you hit.

| Gap | Suggestion |
|---|---|
| Dark mode for the menu and onboarding | Keep both windows light |
| Holding the key while a permission is off | Toast "Camera is off" with the hot pink logo |
| Menu header when typing permission is missing | Same layout as "Camera is off" |
| An edit the model could not make | Keep the field open with the text selected |
| Whether a draft closed with Esc is kept | Keep it in Drafts, so nothing is lost |

**Placeholders to replace:** all draft text, "Before I post", the clock, and the training sentences. "113" and "70" on the Teach screen come from your own 278-word test (original reader and the 50-recording one), so keep them only while they are true. Every number on `40` to `46` is a placeholder.

## Done when

Build a debug launch option that shows each HUD and menu state with the same text as the prototype. Take a 2x picture of each and compare it with the matching file in `pieces/`.

- [ ] Card, bar, tile, toasts and menu match `pieces/`, apart from system-font widths
- [ ] The logo is on the card's own side, with the copy icon opposite
- [ ] Typing capitals with right shift never shows the HUD
- [ ] A 60 second hold works, and each pause locks a sentence
- [ ] Return with a draft open types it, and the app underneath never receives that Return
- [ ] Return with no draft works normally everywhere
- [ ] Recording and reviewing never take focus from the active app
- [ ] Double-tap opens the edit field, and typing goes into it straight away
- [ ] Moving the HUD in Settings takes effect on the next hold
- [ ] It works over a full-screen app and on a second display
- [ ] The menu bar logo looks right on light and dark menu bars, and turns fully hot pink when the camera is off
- [ ] Reduce Motion stops the flicker and the pulsing
- [ ] Training can be stopped, resumed and left running with the window closed
- [ ] Each result screen appears for the right scores, and nothing switches without a click
- [ ] "mouth" appears nowhere in the interface
