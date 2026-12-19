# Third-party notices

Glasses Live's own code is MIT-licensed (see [LICENSE](LICENSE)). It depends on the following,
which are **not** included in this repository. They are downloaded when you build, and each
comes with its own terms.

## Meta Wearables Device Access Toolkit (iOS) 1.2.0

- Source: https://github.com/meta/meta-wearables-dat-ios (fetched by Xcode as a Swift package)
- Terms: by using the toolkit you agree to the
  [Meta Wearables Developer Terms](https://wearables.developer.meta.com/terms), including the
  [Acceptable Use Policy](https://wearables.developer.meta.com/acceptable-use-policy).

## WebRTC (Google), packaged by stasel/WebRTC, M159 (159.0.0)

- Source: https://github.com/stasel/WebRTC (binary downloaded and checksum-verified by
  `scripts/setup.sh`)
- License: BSD 3-Clause, Copyright (c) 2011, The WebRTC project authors. Additional patent
  grant: https://webrtc.googlesource.com/src/+/main/PATENTS
- Full license text: https://webrtc.googlesource.com/src/+/main/LICENSE

## Tools (not shipped in the app)

- [XcodeGen](https://github.com/yonaskolb/XcodeGen), MIT: generates the Xcode project.
- [Wrangler](https://github.com/cloudflare/workers-sdk), MIT OR Apache-2.0: deploys the optional
  session server.

## Services

- OpenAI GPT-Live is a paid API, used under OpenAI's terms and usage policies.
