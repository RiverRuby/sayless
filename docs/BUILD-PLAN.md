# sayless: build plan

For the lead agent and every subagent. `design/SPEC.md` says what sayless looks like and does. This file says how to build it, what is already there, and what will go wrong if nobody checks.

Written from the code at commit `92c5608` of `RiverRuby/sayless`, the private kit in `~/local-models/sayless-local/Mac-Trial`, and the final design. Nothing here was run on Vivek's Mac. Where it says **check**, it is a reading of the code that still needs proving.

**When sources disagree:** Vivek in chat, then `design/SPEC.md`, then this file, then the existing code.

## 1. The goal

One Mac app that Vivek uses every day:

1. Hold right shift, talk without sound, let go, press return. The text lands in the active app.
2. Every screen matches `design/`.
3. He can read sentences, train on them, see an honest score, and switch or go back, all inside the app.

Packaging it for other people comes later and has its own plan, `docs/PACKAGING-PLAN.md`. Don't start it. Do avoid choices that would block it: no paths to this repo or personal user home paths inside the app's own code.

## 2. The shape of it

**A native Swift app in front, the existing Python engine behind it.**

```
sayless.app (Swift, SwiftUI + AppKit)
  menu bar logo, HUD, menu, setup, training screens
  keys, focus, typing into other apps, settings, drafts
        |  JSON lines over stdin and stdout
        +--> engine   python -m sayless.helper        stays running
        |      camera, face tracking, reading, typed edits
        +--> trainer  python -m sayless.train_worker  only while training
               check recordings, train, test, write the result
```

Why this split:

- The design needs exact type, a panel that never takes focus, a custom menu, and keys that are swallowed. All of that is native AppKit work, and `design/SaylessDesign.swift` can be used as it is.
- The model was trained on frames from this exact camera and crop code. Rewriting that in Swift would quietly make it read worse. **Leave the crop and decode path alone.**
- A crash or a slow decode in Python can't freeze the interface.

### Keep, change, replace

| Part | What to do |
|---|---|
| `src/sayless/engine.py`, `lora.py` | Keep. Same outputs before and after |
| `src/sayless/train.py` | Keep the training math. Add progress, stop, and a frozen list of recordings |
| `src/sayless/data.py`, `eval.py`, `config.py` | Keep, with the fixes in section 3 |
| `src/sayless/cli.py`, `bench.py`, `tests/`, `docs/` | Keep working |
| `src/sayless/app.py`, `hud.py`, `macos/`, `scripts/build-app.sh` | Replace. Delete them in their own commit, only after Vivek says the new app works |
| The kit's `silentdict` package, outside the repo | Import it. Don't edit it. Extend it from this repo |

### Where things are

| Path | What it is |
|---|---|
| `~/local-models/sayless-local/` | Everything private. `SAYLESS_HOME` can point elsewhere |
| `Mac-Trial/.venv` | The Python to use |
| `Mac-Trial/.cache/sd/silentdict` | Camera, face tracking, cropping, key listener. Useful: `capture.py`, `activity.py`, `roi.py`, `permissions.py`, `devices.py`, `controller.py` |
| `Mac-Trial/.cache/sd/prompts` | Sentence lists: `calibration_en.txt`, `harvard.txt` |
| `Mac-Trial/visual-95.pt`, `lora.pt` | Vivek's personal models |
| `Mac-Trial/Reading-Recorder` | The separate recorder app he used before. Its clips are exported as zips |
| `data/`, `runs/`, `benchmarks/`, `config.json` | Recordings, training runs, scores, settings |

## 3. What I found in the current code

Check each one, then fix it as part of the work. The first two are bugs Vivek can hit today.

| # | Finding | Where | Do |
|---|---|---|---|
| 1 | **Holding past 12 seconds freezes the app.** The camera ends the clip by itself while the app is still "recording", so the clip is thrown away. On release the app waits forever for a clip that already came | `app.py` `tick_`, `capture.py` `run` | Goes away with pause locking (section 5). Test a 60 second hold |
| 2 | **Copy leaves the app stuck.** It stays in "review", so the key does nothing and the toast never leaves | `app.py` `_handle_frames` | Goes away with the new state machine. Test it |
| 3 | **Takes under about 0.9 s look certain to fail.** The 0.3 s before the key press is only face-tracked one frame in three, and the missing ones count against the 85% rule. "Yes" can't be read | `engine.py` `crop_frames_to_clip`, `capture.py` | `live.py` marks the frames where tracking was tried. Work out the ratio from those, then call the kit's `frames_to_clip` with `min_face_ratio=0`. Don't change the crops themselves |
| 4 | Reading runs on the interface thread, so everything stops while it reads | `app.py` | Goes away with the helper |
| 5 | The key listener can only listen. Return and esc would reach the other app too | `hotkey.py` | New event tap in Swift |
| 6 | Pressing another key while holding only cancels on release | `hotkey.py` | Cancel at once |
| 7 | Every frame keeps a color and a gray image, about 0.9 MB together. A 60 second hold is around 1.6 GB | `capture.py` | Drop `bgr` once a frame is tracked. Cropping only uses `gray` |
| 8 | **Wrong text can become training data.** Whatever gets inserted is saved as the correct label, approved. With "make it Friday", or a misread draft sent anyway, that label is not what he said | `app.py` `log_correction` | Never train on HUD drafts. If saving is on, write `approved: false` |
| 9 | One bad row stops all training. A single digit in one sentence raises an error for the whole set | `data.py` | Skip bad rows in training, keep the reason, show the count. The command line can stay strict |
| 10 | **The guard on the sealed test sentences may not work.** `reading.py` hashes lowercase letters and digits only. `data.py` hashes uppercase text with spaces. The same sentence gives different hashes, so a list made by one never matches the other | `data.py` `prompt_hash`, `reading.py` `key` | Compare every sentence both ways. See Phase 0 |
| 11 | Scoring can compare the wrong things. A new run is always scored on top of `visual-95.pt` and in the slower, more accurate mode, whatever is really in use | `eval.py` `_resolve_candidate` | Score "in use now" and "new" with the same mode and the correct parent |
| 12 | If the chosen adapter file is missing, the engine loads without it and says nothing | `engine.py` | Make it an error, for a missing visual model too. Scoring the untrained `base` model relies on this today, so give it its own switch |
| 13 | A LoRA run trains from scratch on the recordings it is given. Trained on only 50 new ones, it would lose what `lora.pt` learned and score worse | `train.py` | Always train on old and new recordings together. See section 6 |
| 14 | Carrying on after a stop fails if any recording was added since, because the list is part of the run's identity | `train.py` | Freeze the list in the run folder and resume from that. Added test sentences break it too |
| 15 | History keeps 20 drafts with a time but no date, inside `config.json` | `app.py` | New drafts file with full dates |
| 16 | The app is signed ad hoc, so macOS can forget permissions after each build | `build-app.sh` | Sign every build with the same identity (section 7) |
| 17 | The camera permission crash Vivek mentioned. Cause unknown. Suspects: the blocking permission request during launch, and opening the camera even when it was refused, which also leaves a hold stuck | `app.py`, `capture.py` | Reproduce it first if you can. Then ask from Swift, and never open the camera without permission |

For number 10, a sentence is sealed if **either** of these is in `reserved_hashes.json` or the recorder's `reserved.json`:

```python
sha256(normalize(text).replace("'", ""))              # data.py, uppercase with spaces
sha256(re.sub("[^a-z0-9]", "", text.lower()))         # reading.py, letters and digits only
```

`load_reserved_hashes` reads only the first list it finds, and a test expects exactly 55. Leave it, and check each list separately.

## 4. The contract

The lead writes this first, in code, on both sides. Then the subagents can work at the same time without waiting for each other.

One JSON object per line. Every message has `type`. Anything about a hold carries `hold`. Logs go to stderr, never stdout.

**App to engine**

| `type` | Fields | Notes |
|---|---|---|
| `hello` | `protocol: 1` | |
| `load` | `profile`, `visual`, `adapter` | Load beside the old one, then swap. If it fails, the old one stays |
| `camera` | `on`, `device` | |
| `preview` | `on` | About 15 small JPEGs a second, for "Get in frame" and the reader |
| `hold_start` | `hold`, `for: dictate / read`, `sentence?` | Sent the moment the key goes down, so nothing is lost before the HUD appears |
| `hold_end`, `hold_cancel` | `hold` | |
| `edit` | `draft`, `text`, `instruction` | |
| `sentences` | `for: train / test`, `count` | Answered with `sentences` |
| `take_redo`, `take_skip` | `take` or `sentence` | |
| `training_status` | | Answered with `training_status` |
| `use` | `run` | "Use the new one". Answered with `in_use` or `error` |
| `go_back` | | "Go back to the old one". Same answers |
| `result_seen` | `run` | So the menu stops saying "Training finished" |
| `quit` | | Finish and exit |

**Engine to app**

| `type` | Fields |
|---|---|
| `loading`, `ready` | `profile`, `visual`, `adapter` |
| `camera` | `state: on / off / refused / missing / busy` |
| `face` | `seen`, `open` 0 to 1, `steady`, `distance: ok / near / far`, `light: ok / dark`. Up to 15 a second during a hold or preview |
| `picture` | `jpeg` |
| `guess` | `hold`, `index`, `text` |
| `sentence` | `hold`, `index`, `text`. Locked, never changes again |
| `draft` | `hold`, `sentences`, `ms` |
| `nothing` | `hold`, `why: short / still / no_face` |
| `edited`, `edit_failed` | `draft`, `text`, `changed` ranges |
| `take` | `ok`, `take`, `sentence`, `why` |
| `sentences` | `for`, `items` with an id and text each, `have`, `need` |
| `training_status` | `train_count`, `test_count`, `test_needed`, `place` in the reader, `unfinished` run, `unseen` result, `trained_on` date, `can_go_back`. Sent at launch, when asked, and after every take |
| `in_use` | `visual`, `adapter`, `since`, `can_go_back` |
| `error` | `code`, `message`, `fatal` |

The kit has no signal for "Nothing in the way" on screen `05`. Tick it when the face has been tracked in nearly every frame for a second (`steady`).

**Trainer.** Started with `--run`, `--mode`, `--visual`, `--adapter` and `--do new / continue / score`. `score` is for screen `45`: it tests a finished run without training again.

| Trainer to app | Fields |
|---|---|
| `stage` | `check`, `train` or `test`, and `recordings` |
| `progress` | `round`, `rounds`, `done`, `of`, `seconds_left` |
| `skipped` | `count`, `reasons` |
| `result` | `run`, `verdict`, `sentences`, `words`, `wrong_now`, `wrong_new`, `perfect_now`, `perfect_new` |
| `stopped`, `failed` | `run`, `rounds_done`, `rounds`, `why` |

The app sends the trainer `pause`, `resume` and `stop`.

Also build **`scripts/fake_helper.py`**. It speaks the same contract with scripted answers and no camera, models or permissions. Every interface agent works against it.

**Who writes what.** The app owns `settings.json` (side, mode, key, camera, open at login) and `drafts.jsonl`, in a new `app/` folder inside `SAYLESS_HOME`. Python owns `config.json` (which model is in use) and everything under `data/` and `runs/`. Neither writes the other's files. `SaylessConfig` drops fields it doesn't know, so add real ones for the previous model and the date of the switch. The app takes the existing `app.lock` too, so the old and new apps can't run together.

## 5. Dictation

**Key down.** Send `hold_start` at once. Show nothing for 170 ms. If another key is pressed, cancel at once and show nothing.

**Reading while he talks.** Every 650 ms to 1.5 s, read the unfinished sentence again and send a `guess`. Only when the last read is done, never queued. A locked sentence always goes first.

**Locking a sentence.** When his lips have been still for 750 ms (`design/tokens.json`), cut there. Use `movement()` and `mouth_series()` from `activity.py`, measured against his own resting level. Keep up to 0.3 s of stillness on each side of a cut, and never the same lip movement in both pieces, or a word appears twice. Past 9 s, cut at the next pause of 250 ms. By 11 s, cut at the stillest moment of the last 2 s, with no overlap. The model can't take more than 12 s or 300 frames.

**Only for dictation.** When he is reading a training sentence, a pause is part of the take. Never cut it.

Put this in `src/sayless/live.py`, extending `CameraEngine`. The pieces cut from a clip must crop exactly as the same frames would today.

**Finishing the text.** The engine gives plain sentence case with a full stop. The design shows "Thursday?" and "Friday". Add a small step that may change capitals and punctuation only: question openers, "I", days, months. After it runs, compare the words. If any word changed, use the plain version. Names can wait.

**Typed edits.** "Make it Friday" is an instruction. Try these on 30 instructions you write, and keep the best one that takes under about 1.5 s:

1. Apple's on-device model through the FoundationModels framework, if the Mac has macOS 26 or later with Apple Intelligence on. No download. It runs in the app, so `edit` wouldn't go to the engine.
2. A 4-bit Qwen3 4B Instruct with MLX. The kit already has a place for it (`paths.LLM_DIR`). About 2 GB, so **ask Vivek before downloading**.

The 0.5B model in the kit only ranks guesses. Don't expect it to follow instructions. Refuse any answer that is empty, chatty, or far longer than the draft, and keep the field open.

**Typing into the other app.** Keep the current method: the Accessibility route first, then paste with the clipboard put back. After the Accessibility route, read the field back, because some apps report success and insert nothing. Password fields get a copy instead. Never press Return.

**States in the app:** idle, key down, holding, finishing, draft, editing, toast. Write it as one plain state machine with no interface code in it, and test every row of the Keys table in `SPEC.md` against it. If the engine dies, restart it and keep the open draft.

## 6. Training

This is the part with the most ways to be quietly wrong. The screens are `08b` to `08d` and `40` to `46`.

### Reading sentences

- Take sentences from the kit's `prompts/`, mixed three everyday to two Harvard, as `dataset.load_prompts` does.
- Leave out any with digits, more than 12 words, already recorded for either purpose, or matching the sealed list **by either hash**. For test sentences, also leave out any the visual model or adapter was trained on. Their checkpoints list a `prompt/` key for each, and the engine refuses to load a model on a test it has seen.
- Decide whether a sentence is for training or for the test **before** showing it. It never changes sides.
- Save each take the moment it passes: 0.4 to 12 s, face seen, lips moved, 10 to 300 frames. Otherwise show "Hold it for the whole sentence".
- Store crops only, never video, in `data/reader/clips/*.npz` with a `manifest.jsonl` in the same shape as the corrections one. `split` is `train` or `dev`. Each sitting gets its own session id, and test sentences get a separate one even on the same day, because the existing check refuses a session on both sides.
- Redo sets the old take to `approved: false`, the only field the loader checks. Skip offers the sentence again later. Finish later keeps the place.

### Training

`src/sayless/train_worker.py`, started by the app as its own process.

1. **Check.** Load every source: the Reading Recorder zips, his approved sheets, `data/reader`. Then run the existing guards. If training and test overlap, stop. These would trip it on his real data today:
   - Skip bad rows with a reason. Open every clip here, because video rows are only read later, in the middle of training.
   - Skip sealed sentences in **every** split. Never train on them and never score them. The existing guard allows them in tests.
   - Recorder exports are full copies each time, so two zips repeat the same clips. Keep one and don't count it as an error. If he re-recorded a line, the newest export wins.
   - Video sheets need `ffmpeg`. An app opened from Finder can't see Homebrew, so set the path as `scripts/sayless` does. If it's missing, fail and say so. Don't skip those rows.
   - Check before making the run folder, and let `run_training` accept a prepared one. Today a failed check uses up the run's name. "Start over" makes a new run.
2. **Train.** LoRA, three rounds, starting from the visual model in use. The existing defaults, unchanged. Vivek can still run the visual method from the command line.
3. **Test.** Score "in use now" and "new" on the same `dev` sentences, in the mode he has on. `run_eval` can't read `data/reader` yet, so add it.
4. **Write `runs/<id>/result.json`** and send it. Change nothing else.

**Old recordings.** `lora.pt` should list what it was trained on, under `keys` or `training_keys`. Before building this, check that those recordings are still in `data/`. If they are not, tell Vivek. Don't quietly train on the new ones alone.

**Progress.** Add a callback to `run_training` that reports each step. With the callback off, the same seed must give identical weights before and after your change. Prove that with a small made-up set on the CPU.

**Stop and carry on.** Stop between batches. Recovery is saved once a round, so "It finished round 2 of 3" is true. On launch, an unfinished run shows `46`. Keep the Mac awake while it trains.

**Dictation during training.** The app sends `pause` when a hold starts and `resume` when the draft is ready. The trainer pauses between batches. Measure a hold with and without training running.

### The score

```
gain  = for each test sentence: words wrong now - words wrong new
total = sum(gain)
luck  = flip the sign of each gain at random, 10,000 times with a fixed seed.
        The share of those totals that are as big as the real one

untested    fewer than 20 test sentences
not better  total <= 0
better      total > 0 and luck <= 0.05
too close   total > 0 and luck > 0.05
```

Check them in that order. I tried this on made-up readers. With two equally good ones it wrongly said "better" 2 to 4% of the time. A simpler rule, fewer words wrong after ignoring the two best sentences, was wrong 12 to 21% of the time on the same readers, so don't fall back to it.

It also shows why more test sentences matter. A real drop from about 23% to 15% of words wrong was called "better" half the time with 20 sentences, and about 80% of the time with 40.

Unit test it with made-up numbers, including ties and one lucky sentence. Never tune anything on the test sentences.

### Switching

"Use the new one" writes the choice to `config.json` with the old one beside it, then tells the engine to load. If loading fails, put the old one back and say so. "Go back to the old one" does the same in reverse. Check the adapter was trained on the visual model it will be loaded with. Never delete a checkpoint. `config.json` is the only existing file this changes. Clear a run's `feature-cache` and `recovery.pt` once he has chosen.

## 7. The Mac app

- Swift Package in `app/`, macOS 14 or later, no outside packages. It must build with `swift build` and a script that makes the `.app`. Check what is installed first: `swift --version`, `xcode-select -p`.
- **HUD:** an `NSPanel` made with `.nonactivatingPanel` from the start. It can become key only while the edit field is open. It joins all Spaces and shows over full-screen apps.
- **Menu:** the same kind of panel under the status item. An `NSMenu` or a popover can't match the design.
- **Keys:** an active event tap on its own thread. It swallows Return and esc only while a draft is open and no other modifier is down, key-up included. Turn it back on when macOS disables it. Without Accessibility, fall back to listening only, and let him click Insert.
- **Permissions:** Swift asks for the camera, then starts the engine. Set `OPENCV_AVFOUNDATION_SKIP_AUTH=1` for the engine so OpenCV doesn't ask again from a background thread. Request Input Monitoring and Accessibility at step 4, not at launch.
- **One camera owner.** Only the engine opens it. Setup and the reader show the engine's `picture` messages. Two owners can change each other's size and frame rate.
- **Which camera.** macOS and OpenCV can list cameras in a different order. Save the camera's unique ID and map it to the order of the installed OpenCV. Test with two cameras.
- **Hold to test (`02`)** comes before any permission, so the event tap isn't available. Use a local key monitor on that window.
- **Finding the engine.** The build script copies `src/sayless` into the app. Python and the kit are found through `SAYLESS_HOME`. No path to this repo.
- **Signing:** list what exists with `security find-identity -v -p codesigning`. Use an Apple Development identity if there is one. If not, ask Vivek to make a self-signed code signing certificate in Keychain Access. Keep that identity from then on.
- **Don't overwrite the old app.** `sayless.app` and `Sayless.app` are the same file on a normal Mac disk, and the old build script deletes what is there. Until Stop 3, install as `sayless dev.app` with the ID `com.sayless.app.dev`. After Vivek approves it, move to `sayless.app` and `com.sayless.app`, and clear the old permission entries with his OK.
- **`--show <state>`** opens any HUD, menu, setup or training state with the prototype's text. **`--snapshot <state> <file>`** writes it as a 2x picture. Do this first. It is how every screen gets checked.

## 8. How to run the work

### Shared Mac, shared risks

- Every subagent is on the same Mac. **Only the lead** uses the real camera, keyboard, screen or permissions, and runs speed tests or real training, one at a time. Everyone else uses the fake helper, snapshots and the public sample clip.
- A `branch` workspace is a Git worktree, so it only has committed files. Commit `design/`, `.agents/` and `docs/` before starting any subagent.
- A subagent starts with an empty memory. Give it the file sections to read, the folders it owns, the checks to pass, and what it must not touch.
- Have each subagent commit its work. Merge one branch at a time and run all checks after each. Merge **before** closing the subagent, because closing it removes its worktree.

### Phase 0. Set up (lead)

1. Find the handoff. It may be in `sayless-handoff/`, in a second copy such as `sayless-handoff 2/`, or already in the project root. The current copy has `docs/BUILD-PLAN.md` and a "Training" section in `design/SPEC.md`. Put `design/` in the root, and add the files in `docs/`, `.agents/` and `.claude/` to the folders that are already there. Leave older copies out of Git.
2. Make a branch, `native-app`. Commit those folders. Don't push.
3. Record how things are now: run the tests and `./scripts/sayless bench`, and save the exact text and speeds. These are the baseline.
4. Count the recordings by source and split. Counts only. Don't open transcripts.
5. Check the sealed list. Hash each existing training sentence both ways, compare, and report **only how many matched**. If any did, earlier scores may be too good, and Vivek needs to know before he posts numbers.

### Phase 1. Prove the hard parts (lead)

Small throwaway tests. If one fails, change the plan now.

1. The engine, started by the Swift app, uses the camera under sayless's own permission.
2. With TextEdit in front and a draft open, Return types the draft and TextEdit never receives the Return. With no draft, Return is normal.
3. The edit field takes typing while TextEdit stays the active app, and focus goes back.
4. The engine reads a clip while the trainer is running.

Then write the contract, the fake helper, a stub of `src/sayless/reader.py` for the engine agent to call, `--show`, `--snapshot`, and the shared look: colors, fonts, logo, key caps, buttons.

**Stop 1.** Show Vivek the four results, the counts, the sealed list result and anything that needs his decision.

### Phase 2. Build in parallel (six subagents)

| Agent | Owns | Reads | Done when |
|---|---|---|---|
| HUD | `app/Sources/HUD` | SPEC "The logo", "The HUD" | Every state matches `pieces/` |
| Menu | `app/Sources/Menu` | SPEC "The menu" | `20` to `26` match. Drafts save, search, copy and clear |
| Setup and training screens | `app/Sources/Setup`, `app/Sources/Training` | SPEC "Onboarding", "Training" | `01` to `09` and `40` to `46` match and click through with the fake helper |
| Keys and typing | `app/Sources/System`, `app/Sources/State` | SPEC "Keys", sections 5 and 7 here | Every row of the Keys table has a test |
| Engine | `src/sayless/helper.py`, `live.py`, `finish.py`, `engine.py`, `lora.py` | Sections 3, 4, 5 | Same text as the baseline on the sample clips. A 60 s fake hold locks several sentences and stays under 500 MB of frames |
| Trainer | `src/sayless/train_worker.py`, `reader.py`, `verdict.py`, `train.py`, `data.py`, `eval.py`, `config.py` | Sections 3, 6 | A small made-up set goes through check, train, stop, carry on, test, switch and go back |

Each Swift agent also owns the matching folder in `app/Tests`. The lead owns everything else: `app/Package.swift`, `app/Sources/App`, `Contract`, `Look`, `scripts/`, `tests/` shared files and `README.md`. If a subagent needs a contract change, it asks the lead.

When the four app agents are done, merge them: keys and typing, HUD, menu, then setup and training screens. The engine and trainer can still be running.

**Stop 2.** One contact sheet: each design picture beside the built one. Vivek clicks through the app on the fake helper.

### Phase 3. Put it together (lead)

Merge the engine, then the trainer, and swap the fake helper for the real one. Then add typed edits, as its own small job.

**Stop 3.** Vivek dictates with it. Fix what he finds before going on.
**Stop 4.** Vivek reads sentences, trains, sees a result, and switches.

### Phase 4. Check with fresh eyes (two new subagents)

Neither may have written any of it. They report, and the lead fixes.

- **Design and behavior:** go through "Done when" in `SPEC.md` and section 9 here. Compare every picture again.
- **Data and safety:** try to get a test sentence into training, a HUD draft into training, a Return into another app, or a private file into Git.

Then ask Vivek to use it for a few days before touching the packaging plan.

## 9. Checks

- [ ] The sample clips give exactly the baseline text. Speed is within 10%
- [ ] Letting go to seeing the draft: under 450 ms for a 3 second take in Faster
- [ ] 60 second hold: works, no freeze, memory comes back down
- [ ] "Yes" can be read
- [ ] Copy, esc, insert, then hold again: works every time, 20 times in a row
- [ ] TextEdit, Notes, Chrome, Slack, VS Code or Antigravity, and Terminal all receive the text, and none receives a Return
- [ ] The clipboard is the same before and after a paste
- [ ] Unplugging the camera, refusing permission, closing the lid, and locking the screen all recover without a restart
- [ ] Killing the engine during a draft keeps the draft and restarts the engine
- [ ] A rebuild keeps all three permissions
- [ ] The training math is unchanged: same seed, same weights
- [ ] A test sentence placed in the training set stops training. A sealed one is skipped and never scored
- [ ] Two exports of the same recordings train once, with no error
- [ ] Every button on `40` to `46` and the two menu rows sends a message that exists in the contract
- [ ] Stop, quit, reopen, carry on: on the CPU, finishes with the same weights as an uninterrupted run
- [ ] Each of the four results appears for the right scores
- [ ] Going back to the old one restores the exact old text on the sample clips
- [ ] With the network off, everything still works
- [ ] `git log -p` on the branch has no clips, checkpoints, drafts or hashes

## 10. Vivek decides

Use the default unless he says otherwise. Ask at the next stop, not before.

| Question | Default |
|---|---|
| Camera light. Today the camera is on whenever the app runs, which also catches the first 0.3 s | Same as today, off when the screen locks. Measure how long a cold start takes and show him |
| A 2 GB download for typed edits | Ask first. Use Apple's model if it is good enough |
| HUD drafts as training data | Never. Only sentences he read |
| Drafts closed with esc | Kept in Drafts |
| How many test sentences | 20 to show a score. Suggest he reads 40 or more over three sittings, as his own data plan says, because 20 often gives "Too close to call" |
| Deleting the old app code | Only after Stop 3, when he says so |
