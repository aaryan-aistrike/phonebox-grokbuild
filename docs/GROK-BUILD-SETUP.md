# Grok Build desk panel: setup (macOS, Apple Silicon)

How this fork was set up on a Mac with an old Android phone as the panel. It assumes Grok Build (Cursor's
desktop app) is installed and signed in. The panels and scripts are in
[extras/grok-build-desk](../extras/grok-build-desk/README.md).

## 1. PhoneBox and the phone

1. Install PhoneBox as in the main [README](../README.md) (`setup.sh`). Say yes to adb, `nowplaying-cli` and
   start-at-login.
2. Open `http://127.0.0.1:8765` › **Wi-Fi & Tailscale**, turn on *Let the phone connect without the USB cable*,
   **Save**, **Restart**. With Tailscale on the Mac, its Tailscale address is offered to the phone too.
3. **Pair a phone over Wi-Fi**: scan the left QR code with the phone to install the app, the right one to pair.
4. **Updates**: turn off *Install new releases automatically* (step 2 replaces the agent with your own build).

## 2. Build this fork's agent

```
git clone <your fork> phonebox && cd phonebox
extras/grok-build-desk/scripts/install-agent-macos.sh
```

It installs the .NET 10 SDK with Homebrew if needed, runs this fork's tests, builds a self-contained
`osx-arm64` agent, signs it ad hoc, keeps the release build as `PhoneBoxAgent.orig` and restarts PhoneBox.
`--undo` puts the release build back. macOS may ask again to allow incoming connections and Music control.

Then turn on **AI agents › Cursor sessions**: Grok Build chats from the last 24 hours appear in the sessions
data with their titles.

## 3. Cursor usage limits (CodexBar)

PhoneBox reads Cursor's limits only through the `codexbar` CLI.

```
brew install --cask codexbar
open /Applications/CodexBar.app        # turn on Cursor in its settings
codexbar usage --provider cursor
```

The CLI never shows a Keychain prompt in the background, so give it access once:

- **Grok Build's own sign-in** (recommended, never expires while Grok Build is signed in): Keychain Access ›
  *Cursor Safe Storage* (account *Cursor Key*) › Access Control › **+** › `⌘⇧G`
  `/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI` › Add › Save Changes.
  `codexbar usage --provider cursor --source auto --verbose` should then say `source=Cursor.app local auth`.
- **Or a browser session**: `codexbar cookie refresh --provider cursor --allow-keychain-prompt` and choose
  *Always Allow*.

## 4. Pages

Create the three pages and widgets listed in the extras README. For each Custom HTML widget, paste the panel
file into *HTML* and tick *No card background*. For the Spend page's Command widget, paste
`scripts/cursor-spend-updater.sh` into both command boxes and set *Every* to 300 s.

Grok Bot is CodexBar's fourth Cursor limit; the editor's *Limit* menu offers three, so that ring's limit is set
to `3` (shown as "Fourth"/blank in the menu afterwards; leave it).

## 5. YouTube Music

```
extras/grok-build-desk/ytmusic/setup.sh --launchd
```

It installs `ytmusicapi` in `~/.phonebox-ytm`, asks you to copy a `browse` request from Chrome DevTools
(Copy as cURL) and saves the sign-in from the clipboard without printing it, clears the clipboard, refreshes
once, and (with `--launchd`) refreshes every 30 minutes. Then add the shortcut from the extras README. The
first tap asks to let PhoneBox control Google Chrome.

> The copied request contains your Google session cookies. Never paste it into a chat, issue or commit. If it
> leaks, sign out of that Chrome session (Google Account › Security › Your devices) and sign in again. The
> sign-in also stops working when you sign out of YouTube Music; run `~/.phonebox-ytm/venv/bin/python
> ~/.phonebox-ytm/signin.py` with a fresh copy to renew it.

## Known limits

- Cost "today" and the monthly bars are CodexBar's estimates at API list prices; the billed figure is the
  on-demand spend on the Spend page. Cursor's own total is "Cursor-metered" and covers included usage too.
- Grok Build's *Weekly usage* limit is not reported by CodexBar yet.
- Rings round to whole percent (Grok Build rounds small values up).
- Custom HTML panels cannot make the phone vibrate; shortcut taps and the start of a value drag do.
- The Spend updater (and with it the Work page's token data) runs while the Spend page is on screen; with page
  rotation that is every few minutes.

## Optional: the anime galaxy page

Shows an Obsidian vault as a live anime galaxy, and becomes the page the phone rests on. It also keeps the Spend
updater running while that page is showing. Install it after the pages above:

```bash
bash extras/mindscape/phonebox-mindscape.sh
```

It needs two Obsidian plugins first. The full steps are in [extras/mindscape](../extras/mindscape/README.md).

## Removing it

If you installed the anime galaxy page, run `bash extras/mindscape/phonebox-mindscape.sh --undo` first. Then:

`install-agent-macos.sh --undo`; `launchctl unload ~/Library/LaunchAgents/com.phonebox.ytmusic.plist` and delete
it; delete `~/.phonebox-ytm` and `~/Library/Caches/PhoneBoxCursor`; remove *CodexBarCLI* from the *Cursor Safe
Storage* Keychain item; `brew uninstall --cask codexbar`; then PhoneBox's own uninstaller
(`scripts/uninstall.sh --purge --apk`).
