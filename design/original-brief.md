Here's a tight, copy-pasteable UX & asset brief you can hand straight to Claude:

---

### Sayless — macOS Menu Bar, HUD & Icon UX Spec

**Product:** Private, local silent-speech dictation for macOS (Apple Silicon). Hold **Right Shift**, mouth a sentence to the webcam, release → decodes locally in **~150–250 ms** warm (+ ~150 ms postroll) → review & insert into the active app (never auto-sends).

**App architecture:** Menu-bar-only utility (`LSUIElement=true`, no Dock icon) + floating non-activating bottom-center HUD (`NSPanel`) + macOS app icon (visible in Finder, Spotlight, and macOS Privacy permission prompts).

---

#### 1. Icons & Asset Deliverables
- **App Icon (`AppIcon.icns`):** `1024×1024` macOS squircle (exported cleanly down to `16px`).
- **Menu Bar Icon (`NSStatusBar`):** `18×18 pt` logical (`36×36 px` @2x Retina), **monochrome template** (`isTemplate = true` so macOS auto-inverts light/dark menu bars), optional accent/red dot variant for active recording.
- **5 Menu Bar States:**
  1. **Loading** (2–4s cold start while model loads): subtle dimmed/pulsing idle glyph.
  2. **Idle / Ready** (default): quiet, ultra-discreet, minimal visual noise next to Wi-Fi/Clock.
  3. **Recording** (holding Right Shift, 0.4–12s): distinct active silhouette (e.g., lips opening, blinking cursor, or tiny red recording dot).
  4. **Decoding** (~150–300 ms): quick subtle transition/pulse (avoid heavy animations—it's very brief).
  5. **Attention / Error** (missing Camera, Input Monitoring, or Accessibility permission): subtle badge/warning state.

---

#### 2. Floating HUD (`NSPanel`, bottom-center, joins all Spaces)
- **Key constraint:** Must stay **non-activating** during Recording, Decoding, and Review so it never steals focus from the user's editor/chat. Only activates if the user explicitly clicks **Edit**.
- **Anti-flicker rule:** Debounce showing the Recording pill by **~150–200 ms** on key-down so normal `Shift + letter` typing (which auto-cancels) never flashes the HUD.
- **5 HUD States:**
  1. **Recording (0.4–12s):**
     - Compact pill with live **lip-motion visual feedback** (driven by webcam face/mouth tracking—not audio!), subtle **face-not-visible warning** if the camera loses your mouth, and a gentle nudge around ~10s before the 12s cap.
  2. **Decoding (~150–300 ms):**
     - Fast morph (≤120 ms animation) from Recording pill into a compact processing pill (`Reading…` or animated mark).
  3. **Review Draft (default safe mode):**
     - Shows decoded text (1–3 lines), compact metadata (optional latency like `145 ms`, plus room for a subtle low-confidence cue later).
     - Non-activating action buttons: **Insert** (primary — pastes straight into the still-focused app), **Edit** (switches to inline text input; `Return` inserts & reactivates original app; `Esc` cancels), **Copy**, **✕ Dismiss**.
     - Subtle indicator when opt-in **Save Corrections** is on (and later room for AirPods nod-to-insert / shake-to-cancel cues).
  4. **Transient Toast (~1.5s auto-fade):**
     - Brief confirmations/errors: `Inserted`, `Copied`, `Too little lip movement`, `No face detected`, `Permissions needed`.
  5. **Direct Insert / Copy-Only Modes:**
     - Skips Review state; flashes a compact toast showing the inserted/copied snippet for a quick glance.

---

#### 3. Menu Bar Dropdown & Model-Update UX
- **Menu bar popover/menu:**
  - Live status header (Ready/Loading, active profile, last decode ms)
  - Quick switches: **Profile** (`LoRA Fast ~145ms` / `LoRA Accurate ~215ms` / `Standard`), **Hotkey** (`Right Shift` default), **Output Mode** (`Review HUD` / `Direct Insert` / `Copy Only`)
  - Opt-in toggle: **Save Corrections Locally** (shows count of collected local pairs ready to train)
  - **Recent Drafts** (last 10, click to copy)
  - **Permissions status** (Camera / Input Monitoring / Accessibility with quick open to System Settings), Open Reading Recorder, Open Local Data Folder, Quit.
- **Model Update / Retraining Feedback (local M4 Max runs):**
  - Progress state (validating → training epoch X/N → evaluating on held-out `dev-v2`)
  - Clear before/after comparison card (WER / edits delta + latency) with explicit **Promote** vs. **Keep Current** action—never silent replacement.

---

Whenever you and Claude settle on the icon + HUD direction, send it over and I'll fix the camera-permission crash, wire in the new icon/HUD polish, and launch `Sayless.app`!