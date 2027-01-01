# sayless: packaging plan

Start this only after Vivek has used the new app for a few days and says it's good. It turns the app that works on his Mac into one that works on any Apple silicon Mac, with nothing else installed.

`docs/BUILD-PLAN.md` and `design/SPEC.md` still apply.

## What "standalone" means here

A person downloads one file, drags sayless into Applications, opens it, and gets through setup. No Terminal, no Homebrew, no Python, no copy of this repo. After the first download it never needs the network.

## Settle these with Vivek first

| Question | Why it matters | Default |
|---|---|---|
| Who gets it? Just his other Macs, friends, or anyone | Decides signing, hosting and how much support it needs | Friends |
| **Licenses.** The FLARE weights are CC BY-NC 4.0: credit the authors, no commercial use. A model trained from them carries the same terms | It can't be sold or used commercially with these weights. Free sharing with credit looks allowed, but he should confirm | Free, non-commercial, credits in the app and the readme |
| The `silentdict` package. It matches the public project `KeWang0622/silent-dictation`, which is Apache 2.0 | Its code can be included with its license and notice files. Check whether his copy was changed | Include it, keep `LICENSE` and `NOTICE` |
| Where the model is hosted | The original is a 4.8 GB file that shrinks to about 0.8 GB after conversion. Asking every person to convert it is slow and fragile | Host the converted file with credit and the license, if he agrees |
| Does he have an Apple Developer account ($99 a year)? | Without it, macOS blocks the app for everyone else | Needed for anyone but him |

## Never ship

personal models (`visual-95.pt`, `lora.pt`, `motion.pt`, anything in `runs/`), recordings, crops, drafts, `reserved_hashes.json`, logs, or any personal user home path. A script checks the finished app for all of these and stops the release if it finds one.

## The work

**1. Cut the ties to his Mac.** Nothing in the app may point to this repo, `Mac-Trial`, or a system Python.
- New installs keep everything in `~/Library/Application Support/sayless`.
- His existing data is copied there, never moved or deleted.
- `silentdict` moves into the repo as a pinned copy with its license.
- `ffmpeg` is only used to read video sheets. Leave it out of the app.

**2. Put the engine inside the app.**
- Use a relocatable Python (python-build-standalone) in `Contents/Resources/engine`, with pinned packages and a lock file.
- Remove what isn't used: tests, headers, unused parts of torch and transformers. Report the size before and after.
- Apple silicon only, macOS 14 or later.

**3. First run.**
- Download the reading model, the face model and the small ranking model, with progress, resume, a checksum for each file, and a clear message when the disk is full or the network drops. The typed edit model downloads later, the first time someone uses it, if it needs one.
- This needs one screen the design doesn't have. Follow the look of `design/screens/41-training@2x.png`: the logo's line fills as it downloads. Show Vivek before building it.
- Setup and training must work for someone with no personal model. Today LoRA training refuses to start without a personal visual model. Let it start from the original one.
- The "113" and "70" on the Teach screen are Vivek's own result. Keep "in one test", or leave them out for other people. Ask him.

**4. Sign and notarize.**
- Developer ID, hardened runtime, every nested library and program signed from the inside out.
- The Python engine opens the camera, so it needs the camera entitlement as well as the app.
- Add other entitlements only when something fails without them, and write down why.
- `notarytool`, then staple. Vivek enters his own Apple credentials. Never put them in a file or a script.

**5. Release.** One command builds, checks for private files, signs, notarizes, and makes a disk image with a version number and a checksum. It never uploads. Vivek publishes.

**6. Readme and credits.** What it does, which Macs, what it downloads and how big, that video never leaves the Mac, how to remove it completely, and the credits and licenses.

## Prove it

Test on a Mac that has never had any of this, or a fresh virtual machine. A new user account on Vivek's Mac is a useful first pass but not enough, because Homebrew and shared files are still there.

- [ ] Download it through a browser, so macOS treats it as a stranger's app. It opens without warnings beyond the normal one
- [ ] Setup finishes, all three permissions are listed under sayless, and the first sentence types
- [ ] Turn the network off. Dictation, edits and training still work
- [ ] Read 50 and 20 sentences, train, get a result, switch, go back
- [ ] Break the download halfway. It carries on
- [ ] Install a newer version over the old one. Permissions, settings and personal model survive
- [ ] The private file check passes, and fails when you plant a fake checkpoint
- [ ] Vivek's own copy, with his data brought over, reads the sample clips exactly as before
- [ ] Remove it with the readme's steps. Nothing is left behind

## Stops

1. After the questions above are answered.
2. After step 2, with the size and a build that runs from a different folder.
3. After the clean Mac test, before anything is shared.
