# Contributing

Thanks for helping. Bug reports and pull requests are welcome.

## Reporting a problem

Please include:

- iPhone model and iOS version
- glasses model, firmware version (Meta AI › Devices › your glasses › General › About) and the
  Meta AI app version
- the audio route (glasses, AirPods, iPhone speaker) and whether **Use WebRTC's own audio** is on
- what you did, what you expected and what happened
- logs, if you can: Console.app, filtered by the app's bundle ID (categories `audio` and `clips`)

Don't paste API keys, app tokens or clips of people who haven't agreed to be shared.

## Making changes

1. Run `./scripts/setup.sh`, then open `GlassesLive.xcodeproj`.
2. The Xcode project is generated. Change `project.yml` (and run `xcodegen generate`) rather than
   editing project settings in Xcode.
3. Keep your signing values in `Config/Local.xcconfig`. It's git-ignored, so don't commit a Team ID
   or a personal bundle ID.
4. Before opening a pull request:
   - Build for a device and for the simulator.
   - If you touched recording, run the clip self-test (`-clipSelfTest` launch argument) and check
     that the clip has picture, sound and captions.
   - If you touched audio, test a real session on at least one route.

## Style

- Swift 5 language mode, 2-space indentation, and comments that explain *why*.
- User-facing text: plain and short; say what happened and what to do.
