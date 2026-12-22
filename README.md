# Find Yoshi IT

### Pronounced “find yo shit.” Built for the moment you have to.

You saved it somewhere sensible. Unfortunately, that was three Tuesdays ago, and the sensible place was a folder called `New Folder (7)`.

**Find Yoshi IT** is a native macOS launcher and local document search app. Find the app, the filename, or the sentence you remember from a PDF whose name has completely escaped you.

Your files stay where you put them. Search, OCR, embeddings, and the index stay on your Mac. Your NAS may leave the chat. Your catalog does not.

[**Download the latest release**](https://github.com/goldberg-consulting/find-yoshi-it/releases/latest) · macOS 14+ · Release downloads currently target Apple silicon

## Install with Homebrew. Keep the receipts, lose the hunting.

```sh
brew install --cask goldberg-consulting/tap/find-yoshi-it
```

When a new version lands:

```sh
brew update
brew upgrade --cask find-yoshi-it
```

Already running the same version from `~/Applications`? Let Homebrew adopt it:

```sh
brew install --cask --adopt --appdir="$HOME/Applications" goldberg-consulting/tap/find-yoshi-it
```

Adoption requires an identical app bundle; it does not overwrite a different build.
Upgrades retain your existing index and preferences. The cask also leaves the library
intact when uninstalled—two million indexed files deserve better than a dramatic exit.

Requires Apple silicon and macOS 14+. Current releases are ad-hoc signed, not notarized;
if macOS blocks first launch, review it in System Settings → Privacy & Security.
The tap checks for stable releases every 30 minutes, subject to GitHub scheduling delays.

## Command–Space. Summon the thing.

Press **Command–Space**, type a name or query, use the arrow keys to select a result, and press **Return** to open it. **Escape** closes the panel. **Right-click a result → Reveal in Finder** takes you to the actual file or app without opening it. This also works for individual copies in expanded location/version groups.

Because sometimes you don’t want to read `final_FINAL_v6_actually_final.pdf`. You want to know where it lives.

- **Command–1:** applications
- **Command–2:** documents
- **Command–3:** other files
- **Command–0:** everything

In **All**, exact application names come first. Search for `Atlas` and the `Atlas` folder and `Atlas Archive` appear ahead of `Atlas.pdf`. A folder with at least three distinct direct file matches also appears above text-only hits. Counts reflect the matches retrieved for the current search.

Select a folder and press **Return** to open it in Finder, **Command–Return** to reveal it in its parent, or **Tab** to start a new search inside it. Click the folder filter to clear it. The library also offers **Search inside folder**.

Successful opens influence future ranking locally. Application discovery covers standard application folders, running apps, and exact-name macOS registration lookup.

If macOS Vision fails, Find Yoshi IT can use a locally installed Homebrew Tesseract for OCR. If macOS provides no event history, the app watches the source root and reconciles subfolders periodically.

Dependency folders such as `.venv` and `node_modules` are hidden from ordinary results. Explicit directory queries or exact filenames can reveal them. Custom source exclusions still prevent indexing.

If Spotlight already owns Command–Space, disable **Show Spotlight search** in System Settings → Keyboard → Keyboard Shortcuts → Spotlight. The app reports shortcut conflicts; it does not change system shortcuts itself.

## Your library: a controlled archaeological dig

Use **Add a source** to choose folders, external drives, or mounted SMB shares. For a network share, enter your server address and connect through macOS. Credentials are handled by macOS, not stored by this app. Adding a connection alone does not start indexing.

### Your NAS has left the chat

Unplug Ethernet. Wander onto Wi-Fi. Close the laptop. The shares may disappear; their catalog stays put. Remembered SMB sources survive disconnects and app restarts. The app checks after Ethernet/Wi-Fi changes, wake, and mount changes, with a one-minute retry while running. Set the home Wi-Fi name in **Library → Home Network…** (also in the app menu). It defaults to **Gondor**, is saved across launches, and takes effect immediately; known other Wi-Fi networks suppress automatic reconnects. On Ethernet, or when macOS hides the Wi-Fi name, the saved NAS address must answer a bounded SMB reachability check before reconnecting. Only sources you explicitly add to the library are reconnected and indexed. Gondor is a default, not a networking protocol; please replace it if your router owes allegiance to another kingdom.

No dramatic “WHERE IS THE SERVER?” sign-in parade: background reconnects use macOS-saved credentials without sign-in dialogs, allow at most two pending mounts, and cancel mount attempts after 20 seconds. Paused sources are excluded. Missing shares keep their catalog and offline-content settings; returning mounts must match the saved filesystem identity, including the account, before scanning resumes. If saved credentials cannot reconnect, use **Add a source → Connect** to sign in again. Network availability probes have a three-second caller deadline so an unresponsive mount does not block the search engine during routine checks.


Local changes use persistent filesystem-event checkpoints and a durable reconciliation queue. Recent changes have a dedicated indexing lane alongside the background scan; changes inside an active full scan move their subtree ahead of the remaining walk. Embeddings run in batches on two workers while database writes remain serialized. The old vector lookup buckets are no longer generated because search does not use them. These are bounded concurrency improvements, not a guarantee that every update finishes within a fixed deadline; a slow directory read or OCR operation can still delay work. Network sources reconcile periodically and on reconnect. Closing the library window leaves the menu-bar app running. **Launch at Login** is optional.

**Source health** reports indexing progress, unsupported formats, failures, and local index size. Source settings control exclusions, OCR, and whether cached passages remain searchable offline. Removing a source removes its cached index, not the original files.

## It reads the documents. You get the credit.

A filename is a clue. “That paragraph about replication” is also a clue. Here’s what does the digging:

- Filename and full-text retrieval use SQLite FTS5, including an indexed filename substring lookup.
- **Names** puts filename matches first, followed by matching contents; macOS metadata supplements local filenames during indexing.
- **Exact**, **Hybrid**, and **Semantic** offer phrase, combined lexical/semantic, and meaning-based retrieval.
- Apple NaturalLanguage provides on-device English sentence embeddings. Eligible passages use an exact, streaming scan of compact int8 vectors, with a native vectorized scorer. Repeated passages are reduced to the strongest passage per content before ranking. Legacy bucket data is retained for compatibility but is not used for queries.
- Text, Markdown, source code, HTML, RTF, PDF, DOCX, XLSX, PPTX, CSV/TSV, and common images are supported. Vision provides local OCR.
- Results retain locations such as PDF pages, Markdown lines, slide numbers, and spreadsheet cells. Unsupported formats remain discoverable by filename.

No query or document telemetry, cloud inference, or bundled remote model service is used. Network access is needed when you connect to a share. The optional benchmark script separately downloads a model for local evaluation.

## Build it yourself, you magnificent nerd

Requires Xcode with the macOS SDK and Swift 6. Targets macOS 14 or later.

```sh
./scripts/package-app.sh release
open 'build/Find Yoshi IT.app'
swift test --disable-sandbox
```

To build directly into your Applications folder:

```sh
./scripts/package-app.sh release "$HOME/Applications/Find Yoshi IT.app"
```

The package uses Apple frameworks and system SQLite without third-party Swift package dependencies. The script creates and verifies an ad-hoc signature. Developer ID signing and notarization are not configured.

Internal module names, the bundle identifier, and `~/Library/Application Support/FindAnything/` retain their original identifiers for compatibility with existing indexes and preferences. The executable is `FindYoshiIT`.

Development options include `--data-dir /absolute/path`, `--index-folder /absolute/path`, `--search 'query'`, and `--smoke-test`. Keep the index on local storage rather than SMB. Generated artifacts and runtime databases are excluded from version control.

## Things this app cannot manifest through sheer confidence

This is an early implementation, not an omniscient filing goblin. Million-file performance and retrieval quality on representative user corpora are not validated. Slow or disconnected shares can delay filesystem work. Semantic search currently supports English; embedding relevance remains experimental and must be evaluated against representative queries.

Extraction has per-file size, passage, page, and OCR limits. Partial coverage is reported. Office embedded objects, iWork, archives, mail connectors, and audio/video transcription are not implemented. Offline excerpts reflect the last confirmed access state; reconnecting permits fresh permission checks.

The test suite exercises indexing persistence, filesystem replay, extraction, access rules, metadata queries, application discovery, ranking, keyboard opening, and revealing results in Finder. Fixtures are synthetic and created in temporary folders.

The optional retrieval benchmark uses `Tests/Fixtures/retrieval-benchmark.json`, `scripts/benchmark-apple.swift`, and `scripts/benchmark-retrieval.py`. It requires Python with `numpy` and `fastembed`; the app itself does not. The fixture is a small hand-authored sanity check, not a benchmark of private documents. Do not commit benchmark outputs from a real library.

Implementation references: [Apple sentence embeddings](https://developer.apple.com/documentation/naturallanguage/nlembedding/sentenceembedding(for:)), [Apple text recognition](https://developer.apple.com/documentation/vision/vnrecognizetextrequest), and [SQLite FTS5](https://www.sqlite.org/fts5.html).

## For people who bring a stopwatch to a search box

Respect. Here are the instruments.

Names, contents, and metadata run independently and publish results as each channel finishes.
Dedicated read-only WAL connections keep name lookup, content search, and previews separate from
indexing. Query cancellation interrupts SQLite work; selecting a streamed result retains its identity
when metadata is replaced by an indexed result. App copies with the same bundle identifier are
collapsed, preferring the running copy.

Use a local SQLite backup for reproducible comparisons:

```sh
swift run -c release FindYoshiBenchmark /path/to/snapshot.sqlite --migrate --names-only
swift run -c release FindYoshiBenchmark /path/to/snapshot.sqlite
```

`--migrate` updates the snapshot schema; omit it for a read-only measurement of an up-to-date index.
The benchmark emits JSON lines for synthetic queries, with total time and per-stage durations.
These are engine timings, not end-to-end keyboard-to-paint measurements. First-call and repeated
warm timings should be reported separately. Store output under ignored `build/`.

`scripts/benchmark-vector-recall.py` compares the native packed scorer with a dense reference and
the legacy bucket lookup on a deterministic sample. Its output records numerical error and recall,
with an explicit tolerance for tied vectors. This tests lookup accuracy, not whether a passage answers
a user's question. The hand-authored embedding fixture is a separate relevance check; passing a
small synthetic set does not establish accuracy on a personal library.

### Local semantic reranking and document questions

The optional [BGE-small-en-v1.5](https://huggingface.co/BAAI/bge-small-en-v1.5) model runs locally through Core ML. It reranks up to 40 search candidates and searches passages inside the selected document. Filename matches retain priority. The existing Apple embedding index remains the candidate source; this is not a full index migration, and reranking cannot recover candidates that were never retrieved.

In the Library, select a document, enter a company or topic in **Search this document**, and press Return. Then replace the query with a follow-up such as **What dates did I work there?** and press Return. The topic stays scoped to that document. A visible search trail and **Back** button restore earlier questions and evidence; **What about Acme?** switches the topic. A reference such as **there** without an established topic prompts for clarification. This is deterministic local context handling, not a general-purpose chat model. Results show verbatim passages with source locations and adjacent context, rather than generated answers. **Show entire document** clears the topic. Switching documents also clears it.

Document search examines up to the first 300 extracted passages, with a three-second inference budget; partial searches are labeled. Global reranking has a one-second inference budget. Model loading and individual predictions can exceed these soft budgets. Queries and document text are not uploaded. Without model assets, global search continues with the existing model and document search falls back to word matches.

Build model assets on macOS with Python 3.11 and Xcode:

```sh
python3.11 -m venv build/model-env
build/model-env/bin/pip install -r scripts/requirements-semantic-model.txt
build/model-env/bin/python scripts/prepare-semantic-model.py
./scripts/package-app.sh release
```

The converter downloads a pinned model revision, validates Core ML output against PyTorch, and includes the model's MIT license. Model weights and private evaluation fixtures stay outside Git. `FINDYOSHI_MODEL_DIR` can select another asset directory for packaging or testing. A build without assets uses the fallback described above.

To repeat the synthetic retrieval evaluation:

```sh
FINDYOSHI_MODEL_DIR="$PWD/build/semantic-model" swift run -c release FindYoshiEmbeddingBenchmark Tests/Fixtures/retrieval-benchmark.json build/retrieval-evaluation.json
```

The 16-query / 32-passage fixture measured top-1 retrieval at 25% for Apple's sentence embeddings and 87.5% for native BGE (top-5: 75% and 100%). This small synthetic benchmark measures embedding ranking, not end-to-end accuracy across a personal library. Private documents should never be added to the public fixture.

Natural-language lookup removes conversational filler and expands a small explicit set of equivalents (for example CV/résumé and presentation/slides/deck). Content retrieval combines an all-concepts pass with a broader partial-match pass, retaining document diversity before result limits. Quoted queries, paths, filenames with extensions, and Exact mode preserve literal behavior. Default Names mode does not trigger an expensive whole-library vector scan simply because a query is long. Hybrid/Semantic modes still use the existing vector candidate search; replacing that scan with a persistent approximate-nearest-neighbor index is future work.
