# Code, models and other materials

The [MIT license](LICENSE) covers esoji’s original code. The source tree does not ship model
weights, the Python environment, Apple frameworks or test photo libraries. Keep the applicable
notices with any materials you redistribute.

| Component | How it is used | Provenance and notices |
| --- | --- | --- |
| EmbeddingGemma 2 | On-device search on Mac, iPhone and iPad | [Google model card](https://huggingface.co/google/embeddinggemma-2), [usage policy](https://ai.google.dev/gemma/prohibited_use_policy) |
| Core ML conversion and tokenizer | On-demand mobile search pack | [Pinned repositories, revisions and hashes](iPhone/Esoji/ModelDownloader.swift), [conversion notes](iPhone/README.md), [notices](iPhone/Esoji/Notices.txt) |
| FaceNet | Generated locally for the mobile app, with six-bit weights | [facenet-pytorch, original FaceNet and VGGFace2 credits](iPhone/Esoji/FaceModel/LICENSE.md), [conversion](scripts/convert-face-model.py) |
| Swift dependencies | Tokenization and support libraries | [Locked versions](iPhone/Esoji.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved), [notices](iPhone/Esoji/Notices.txt) |
| Mac worker and tools | Local inference, indexing and testing | [Direct dependencies](taste/pyproject.toml), [locked Python packages](taste/uv.lock), [uv](https://github.com/astral-sh/uv) |
| Apple SDKs and optional services | PhotoKit, Core ML, Apple Intelligence and Maps | [Apple developer agreements](https://developer.apple.com/support/terms/) |

The Mac release script bundles uv. Check its notices and those of each dependency when changing
the packaging. Optional Claude Code and Codex integrations use a separate installation and account.
The website’s demo media, screenshots, branding and third-party datasets are outside the code license.
Use your own artwork and test photos for derivative distributions.
