# esoji

Search your Apple Photos library in your own words, compare near-duplicates and find pictures
worth keeping. esoji runs on Mac, iPhone and iPad. Search and photo indexing run on your device.

[Download for Mac](https://github.com/santekotturi/esoji/releases/latest/download/esoji.dmg) · [Website](https://santekotturi.github.io/esoji/) · [Privacy](https://santekotturi.github.io/esoji/privacy.html) · [Support](https://santekotturi.github.io/esoji/support.html)

https://github.com/user-attachments/assets/1db1dddc-08d8-46f9-b8be-deecd32ecafa

[Watch the demo on the website](https://santekotturi.github.io/esoji/#demo) · [Watch in portrait](https://santekotturi.github.io/esoji/demo/esoji-demo-9x16.mp4)

Open the signed Mac download and drag esoji to Applications. For iOS, see the
[iPhone and iPad build instructions](iPhone/README.md#build-and-install).

## What it does

<table>
<tr>
<td width="50%"><img src="https://github.com/santekotturi/esoji/releases/download/screenshots/feature-search.jpg" alt="A search for sunset mountain tops"><br><b>Search in your own words</b>: “the dog on a summit”, “sunsets from the van”</td>
<td width="50%"><img src="https://github.com/santekotturi/esoji/releases/download/screenshots/feature-hearts.jpg" alt="Suggested Favorites"><br><b>Suggested Favorites</b>: your best photos you haven't favorited yet</td>
</tr>
<tr>
<td><img src="https://github.com/santekotturi/esoji/releases/download/screenshots/feature-albums.jpg" alt="Suggested Albums"><br><b>Suggested Albums</b>: trips and moments, ready to create</td>
<td><img src="https://github.com/santekotturi/esoji/releases/download/screenshots/feature-duplicates.jpg" alt="Duplicates"><br><b>Duplicates</b>: near-identical shots grouped, the best one kept</td>
</tr>
</table>

## Mac requirements

- A Mac with Apple silicon (M1 or later) and macOS 26 or later
- About 6 GB of free space
- Your photos in Apple Photos
- Optional, for search understanding and the chat on your Mac: Apple Intelligence, turned on, on a Mac that supports it
- Optional, instead: [Claude Code](https://claude.com/claude-code) (a paid Claude plan) or
  [Codex](https://developers.openai.com/codex/cli), installed and signed in. Without any of these,
  search gives instant results and suggestions, duplicates, hiding and Morning esoji all still work.

The first time you open it, esoji asks for access to Photos, then downloads its search engine and image model
(about 3 GB). After that it reads your library in the background. You can use it right away; search gets better as it
goes, and a large library takes a few hours.

## Private by design

- **Local processing.** Understanding your pictures (EmbeddingGemma 2 and Apple Vision), search,
  suggestions, duplicates and face matching all run on your Mac. No account, no analytics.
- **With Apple Intelligence, all of it can run on your Mac**: understanding photos, search, refining searches and the
  chat. It works offline after the one-time setup download.
- **Claude Code and Codex are optional and get text only.** The chat and smarter search can use Claude (Anthropic) or
  Codex (OpenAI) instead, only after you turn one on. Before anything is sent, photo ids become handles like `S3.12`,
  People names become stand-ins like `PERSON_A` (unless you choose to share names), and emails and phone numbers are
  removed. They never see your photos, thumbnails, face data or file names.
- **The assistant can't change anything.** Whichever it is, its tools run in a sandbox with no network and can only
  propose. esoji changes your library only when you press Apply. Deleting asks you first, then macOS asks again, and
  deleted photos stay in Recently Deleted for 30 days.
- **Morning esoji** (optional) is made on your Mac at night: the best new photos to favorite, an album when a trip is
  over, new duplicates. Nothing is sent anywhere.

The [download page](https://santekotturi.github.io/esoji/#security) has a diagram of what stays on your Mac and what
Claude Code or Codex see.

## Mac updates

esoji checks for a new version at most once a day and tells you only when there is one. The check asks GitHub for
the public page of esoji's latest release, with an `esoji/<version>` User-Agent: nothing about you or your photos.
Turn it off in **Settings → Updates**, or check yourself with **esoji → Check for Updates…**. To update, download again
and replace the app in Applications. Your settings and index stay.

## Build from source

For Mac, use Apple silicon, macOS 26 or later, Xcode 27 and [uv](https://docs.astral.sh/uv/).
The default build uses ad hoc signing and leaves your installed app alone.

```sh
gh repo clone santekotturi/esoji
cd esoji
(cd taste && uv sync --locked)
scripts/build-app.sh
open build/esoji.app
```

For iPhone and iPad, use the iOS 27 SDK. Run `scripts/bootstrap-face.sh` once and open
`iPhone/Esoji.xcodeproj` in Xcode. Choose the Esoji scheme and an iOS simulator.
The [mobile guide](iPhone/README.md#build-and-install) covers local signing and model delivery.

| Directory | Contents |
| --- | --- |
| [App](App/) | Mac SwiftUI app, PhotoKit integration and assistant controls |
| [taste](taste/) | Python worker for search, favorites, suggestions and chat tools |
| [Core](Core/) | Swift indexing, ranking and search logic with parity tests |
| [iPhone](iPhone/) | iPhone and iPad app and the on-demand model extension |
| [schema](schema/) | SQLite schema shared by both platforms |

## Contributing

Read the [contributor guide](CONTRIBUTING.md) for setup, tests and photo safety rules.
Use [issues](https://github.com/santekotturi/esoji/issues/new) for bugs and ideas.
For sensitive reports, follow [SECURITY.md](SECURITY.md). Please use synthetic examples.

## License

[MIT](LICENSE) for the original code. See [third-party materials](THIRD_PARTY.md)
for model sources, licenses, notices and artwork.
