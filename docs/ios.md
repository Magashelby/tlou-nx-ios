# Building & Running `tlou-ios` on iPhone 15 Pro (without a Mac)

> **Important:** Never upload Sony/Naughty Dog game files, `generated/`, `image.bin`, or a full `.ipa` to a **public** repository. If you use GitHub Actions for a full build, use a **private** repository only.

## Requirements

- **iPhone 15 Pro** (A17 Pro, 8 GB RAM, iOS 17.4+ — recommended with **Extended Virtual Addressing** + **Increased Memory Limit**, e.g. paid Apple developer certificate / signing service, or TrollStore/LiveContainer/GetMoreRam).
- **Windows PC** with **Docker Desktop** (Linux containers) and ~100 GB free disk space.
- Your own decrypted PS4 copy of **The Last of Us Remastered (`CUSA00557`, update `1.11`)** merged in one folder (`eboot.bin`, `data.psarc`, `patch.psarc`, `build/ps4/main/`, `sce_module/`, `sce_sys/`).
- Optional Bluetooth/USB-C controller (**DualSense**, **Xbox**, **Backbone One**) — touch controls are also built in and auto-hide when a controller connects.

---

## Step 1. Translate & pack the game on Windows

Run this PowerShell command from the `tlou-nx` folder, pointing to your decrypted PS4 `CUSA00557 v1.11` folder:

```powershell
powershell -ExecutionPolicy Bypass -File tools\ios\recomp_on_windows.ps1 "D:\CUSA00557"
```

This does NOT build Switch shaders (saving hours) and produces two outputs in `out\`:
1. `out\ios-game\` (~23 GB) — packed archives, pre-decoded audio, and repacked movies for iPhone.
2. `out\ios-generated.tar.gz` — recompiled C sources + `image.bin` + `edits.bin` for compiling the iOS binary.

---

## Step 2. Compile `tlou-ios.ipa` in the cloud (no Mac needed)

### Option A: Codemagic (Recommended — 500 free `mac_mini_m2` minutes/month on private repos!)
1. Create a **private** GitHub (or GitLab/Bitbucket) repository with this code.
2. Sign in at [codemagic.io](https://codemagic.io) and connect your **private** repository (choose `codemagic.yaml`).
3. To test first without game files, run workflow **`tlou-ios-compile-check`**.
4. For the real playable `.ipa`:
   - In Codemagic → **Environment variables**, add a secret variable `GENERATED_ARCHIVE_URL` pointing to a private temporary download link of your `out\ios-generated.tar.gz` (or commit `generated/` strictly inside your **private** repo).
   - Run workflow **`tlou-ios-full-ipa`** on `mac_mini_m2` and download `tlou-ios.ipa` from **Artifacts**.

### Option B: GitHub Actions (Private repository only)
1. Push this repo to your own **private** GitHub repository.
2. First, verify everything compiles cleanly by running **Actions → Build tlou-ios (iPhone IPA) → Run workflow** with `mode = compile-check` (requires no game files).
3. For the real playable `.ipa`, run **Actions → Build tlou-ios (iPhone IPA) → Run workflow** with `mode = full-ipa` and pass a private temporary link to your `out\ios-generated.tar.gz`.
4. Download `tlou-ios.ipa` from the workflow **Artifacts**.

---

## Step 3. Install & transfer game files to iPhone 15 Pro

1. Install `tlou-ios.ipa` onto your iPhone 15 Pro from Windows using **Sideloadly** or **SideStore / AltStore** (make sure the `increased-memory-limit` and `extended-virtual-addressing` entitlements are preserved — without `extended-virtual-addressing`, iOS cannot reserve the 6 GB guest virtual address space).
2. Open **tlou-ios** once so it creates its `Documents/game/` folder.
3. Connect iPhone 15 Pro over USB-C and copy the contents of `out\ios-game\` into **On My iPhone → tlou-ios → game/** (via iTunes / Apple Devices app File Sharing, 3uTools, or the iOS Files app).
4. Tap **Check Files & Launch** inside the app.

---

## Troubleshooting & Logs

- All runtime logs and crash traces are saved automatically to **Files → On My iPhone → tlou-ios → log.txt**.
- Settings can be edited in **tlou-nx.toml** (same folder) or in-game via **L1 + R1 + Touchpad** (or the `⚙` button on the touch overlay).
- If the app hits iOS memory limits on heavy scenes, keep default mip trimming enabled (do **not** set `KEEP_FULL_MIPS=1`) and lower `scene_height` in `tlou-nx.toml` (e.g. `504` or `540`).
