# Contributing to esoji

The Mac app uses a SwiftUI interface and a local Python worker. The iPhone and iPad app
uses Swift, Core ML and the shared Core package. Only the Mac app offers optional cloud assistants.

## Build and run

You need Xcode 27, macOS 26 on Apple Silicon, and [uv](https://docs.astral.sh/uv/).

```sh
(cd taste && uv sync --locked)
./scripts/build-app.sh      # builds build/esoji.app, signed ad hoc
open build/esoji.app
```

With ad hoc signing macOS may ask for Photos access again after each build. To avoid that, sign with one of your
own certificates: `ESOJI_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" ./scripts/build-app.sh`.

The first launch downloads the image model (about 3 GB) and indexes your library. Use a test library if you'd rather
not point a development build at your own photos: esoji reads the System Photo Library, so create a library (hold
Option while opening Photos), then choose Photos > Settings > General > Use as System Photo Library. Switch back the
same way.

## iPhone and iPad

Follow the [iOS instructions](iPhone/README.md#build-and-install). The simulator needs no team,
distribution certificate or App Store Connect key. Run the full safety check after generating FaceNet.
Use disposable photos and confirm both cancel paths when testing removal.

## Before you open a pull request

```sh
(cd taste && uv run --locked pytest)        # privacy, sandbox, handles and search tests, on synthetic data
swift test --package-path Core
./scripts/check-safety.sh --source   # all source checks, no generated model required
./scripts/check-codex-events.sh
./scripts/check-on-device-chat.sh   # if you touched the on-device chat: a few turns on a synthetic index (Apple Intelligence)
```

`check-safety.sh` fails the build if a change breaks one of esoji's promises. Please keep them:

- **Only a person deletes.** Deleting photos needs a real mouse click in a confirmation dialog
  (`HumanDeleteConfirmation`). No code path, plan or tool may produce one.
- **The assistant proposes, the person applies.** The chat's tools (`taste/src/taste/mcp_server.py`) read the index and write
  proposals. None changes Photos.
- **The assistant only with consent, through one door.** Python reaches Claude Code or Codex only through
  `cloud.run_assistant`; the app only through `ChatService`. Both check the person's choice first, and consent is per
  provider: agreeing to Claude never covers Codex. Codex runs only with the lockdown flags in `CodexCommand.lockdown`
  and `cloud.CODEX_LOCKED_DOWN` (no personal config, read-only sandbox, no shell or web, esoji's tool server only).
- **On this Mac means on this Mac.** The Apple Intelligence chat (`OnDeviceChat.swift`) uses
  `SystemLanguageModel.default` only, never Private Cloud Compute. FoundationModels is imported only there and in
  `OnDeviceSearch.swift`. The chat reaches its tools only through `ToolServerClient`, which starts the same sandboxed
  tool server as Claude Code and Codex (`AgentSandbox.toolServer()`). No network API in those files. Only that server
  may skip consent and aliases (`cloud.on_device_chat`).
- **Handles, not details.** Tools answer with set handles (`S3`, `S3.12`) and, unless names are shared, aliases
  (`PERSON_A`). Never return photo ids, and send only the fields a request needs.
- **Sandboxed tools.** The chat's tool server runs in `taste/src/taste/sandbox.sb`: no network, writes only to the index.
- **Digests only propose.** Morning and Weekly esoji (`taste/src/taste/digest.py`, `Services/Digests.swift`) read the
  index and store digests. The nightly job never changes Photos or writes a plan; a plan is made only when the person
  opens a section. Notifications carry counts only.
- **Forget means forget.** When a photo is hidden or deleted, everything derived from it goes (`index.prune`).

## Privacy in issues and pull requests

Use synthetic examples and remove credentials, library paths and personal identifiers from diagnostics.
For sensitive issues follow [SECURITY.md](SECURITY.md). Keep changes to the iOS project in
`iPhone/project.yml` and regenerate with XcodeGen. Keep generated model files and signing assets local.

## License

By contributing you agree your contribution is licensed under the [MIT License](LICENSE).
