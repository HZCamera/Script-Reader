# Sides Prompter for iPhone

The same Sides Prompter as the website, as a native iPhone and iPad app:

- Apple's on-device speech engine (iOS 26 and later) with near-instant results. Older iOS uses the previous engine.
- One shared mic feed, so "Predict ahead" works on iPhone.
- Picks up a Comtek or USB interface automatically.
- Phone buzzes on every cue (toggle in Settings › Mark cues).
- Fully offline once Apple's speech model has downloaded.

## Build and install (free Apple ID, your own iPhone)

1. Open `SidesPrompter.xcodeproj` in Xcode.
2. Click the blue **SidesPrompter** project at the top of the left sidebar, then the **SidesPrompter** target, then **Signing & Capabilities**.
3. Tick **Automatically manage signing**, and pick your name under **Team**. (No team? Xcode › Settings › Accounts › + and sign in with your Apple ID.)
4. If Xcode says the bundle identifier is taken, change `com.hzcamera.sidesprompter` to something unique, such as `com.yourname.sidesprompter`.
5. Plug in your iPhone, unlock it, tap **Trust**. Pick the iPhone in the device menu at the top of Xcode.
6. Press **Run** (▶).
7. First time only, on the iPhone: Settings › General › VPN & Device Management › your Apple ID › **Trust**. Also turn on Settings › Privacy & Security › **Developer Mode** if asked, and restart.

With a free Apple ID the app stops opening after 7 days. Plug the phone in and press Run again to renew it.

## Updating the script view

The script view is `../../index.html` (the website). After changing it, run `./update-web.sh` here, then Run again in Xcode.
