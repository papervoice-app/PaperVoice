<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/icon-dark.png">
  <img height="192" src="docs/images/icon-light.png" alt="PaperVoice app icon">
</picture>
</p>

<h1 align="center">PaperVoice</h1>

<p align="center">Research papers and books, read aloud on your iPhone, iPad and Mac.</p>

<p align="center">
<a href="https://papervoice-app.github.io">Website</a> ·
<a href="https://papervoice-app.github.io/install/">Install</a> ·
<a href="https://github.com/papervoice-app/PaperVoice/releases">Releases</a> ·
<a href="docs/kokoro-sample-r2vul.m4a">Voice sample</a> ·
<a href="docs/spec.md">Design spec</a>
</p>

<p align="center">
<img src="docs/images/screenshots/library-books.png" width="19%" alt="Books shelf">
<img src="docs/images/screenshots/reader-highlight.png" width="19%" alt="Reader with a highlighted sentence">
<img src="docs/images/screenshots/reader-formula.png" width="19%" alt="Formula rendered in the reader">
<img src="docs/images/screenshots/reader-table.png" width="19%" alt="Table with a highlighted row">
<img src="docs/images/screenshots/notes.png" width="19%" alt="Highlights and notes">
</p>

<p align="center">
<img src="docs/images/screenshots/ipad-library.jpg" width="32%" alt="iPad library with the paper grid and a Continue card">
<img src="docs/images/screenshots/ipad-reader.jpg" width="32%" alt="iPad split view with a paper open in the reader and the mini player">
<img src="docs/images/screenshots/ipad-sepia.jpg" width="32%" alt="iPad reader in the Sepia theme beside the library">
</p>

---

## What it's for

* Listening to research papers and books while commuting, walking, cooking or resting your eyes
* Getting through dense papers by ear without the voice stumbling over formulas, tables, citations and acronyms
* Keeping everything on your device: import, speech and the default question answering all run offline
* Highlighting and taking notes as you listen, then finding them again across your library

## Features

**Import**
* PDFs, arXiv papers and EPUB books, rebuilt into a clean, reflowed reading view
* arXiv papers use arXiv's HTML version, so tables keep their real cells and formulas keep their LaTeX
* Other PDFs are converted on the device: headers, footers and page numbers removed, two-column pages read in order
* Equations in PDFs are read from a small image of each one, so they are typeset and spoken properly. This needs either a downloaded model that runs on the device (GLM-OCR or Uzhi-OCR Luma) or a Gemini API key
* Long PDF books and textbooks read in full; DRM-protected EPUBs are refused with a message
* Add a paper from an arXiv, ACM, IEEE or DOI link; PaperVoice finds a free copy through OpenAlex, and says so when there isn't one
* Share a link from Safari or any app with the Add Paper from Link shortcut ([setup](docs/install.md#sharing-links-to-papervoice))

**Listening**
* Two on-device neural voices, Kokoro-82M and Pocket TTS, downloaded on first use; the Apple voices work with no download
* Background audio, lock-screen and AirPods controls
* Speed from 0.75x to 2.5x, with the listening time left for each paper
* Sleep timer: stop after a set time or at the end of the section
* Formulas spoken as a sentence about what they mean, or symbol by symbol
* Tables summarised in a sentence or two, or read row by row
* Abbreviations the paper defines read as words: after "vulnerability detection (VD)", "VD" is read in full
* Citations, footnote marks, references and the appendix skipped
* Technical words said properly: "capabilities", plural acronyms like "LLMs", and words such as "conduct" or "present" stressed as a verb or a noun depending on the sentence

**Reading**
* The sentence being read is highlighted; focus mode dims the rest
* Figures and tables move next to the paragraph that first mentions them
* Short "In short" summaries at the top of each section
* Find in paper (⌘F) searches text, table cells, captions and formulas
* Switch between the reflowed text and the original PDF at the same spot; in the PDF, the page follows the voice
* Five themes like Apple Books: Auto, White, Sepia, Gray and Black; with Dim Light on, Auto turns gray or black when you lower the screen brightness
* Full screen reading (⌃⌘F on iPad); tap to bring the controls back
* On the Mac, full screen is a focus mode on one paper: the library columns hide and a footer shows the section, percent read and time left

**Highlights and notes**
* Highlight a sentence, a table row or a whole formula in one or two taps, in five colours
* Add typed or handwritten notes; Apple Pencil snaps highlights to the text on iPad
* Reviewing your own draft? Mark a sentence, table row or equation as an issue, then work through the open ones and copy them as a checklist
* One list of every highlight and note, filterable and exportable as Markdown, with formulas shown as rendered math

**Ask about this paper**
* Answers from the paper's own text, with numbered sources that jump to the paragraph, table or equation
* Runs on the device with Apple Intelligence by default
* Optional Gemini engine with your own API key: it reads the whole paper and can search the web, with web sources shown as links. The key stays in the Keychain, and the paper's text goes to Google only when you pick Gemini

**Library**
* Modelled on Apple Books: covers, a Continue shelf, collections and full-text search
* Separate Papers, Books and Notes tabs; long PDFs without an abstract go to Books on their own, and any item can be moved
* Deleted papers stay in Recently Deleted for 30 days, where you can restore them
* Papers show their date: the arXiv submission month, or the date in the PDF or EPUB
* Topics sorted on the device with Apple Intelligence, such as Software Engineering › Agentic Testing; edit any paper's topics yourself
* Similar Papers, Cited by and References for any paper, from Semantic Scholar and OpenAlex
* iPad sidebar, split view, multiple windows, drag and drop and keyboard shortcuts
* Sync between iPhone, iPad and Mac through any folder, such as iCloud Drive

**Mac**
* A Mac app for Apple Silicon, built from the same code with Mac Catalyst
* One window toolbar with an Add menu, and menu bar commands for Add from Link, Toggle Original PDF, Play/Pause and speed
* A Paper menu for the open paper, and Ask and Notes in a panel beside the text
* A Settings window on ⌘,

Listen to [41 seconds of the voice](docs/kokoro-sample-r2vul.m4a) reading a heading, a sentence, an equation and a table row from the R2Vul paper.

## Installing

The [install page](https://papervoice-app.github.io/install/) walks through it step by step. The guides below cover every option in detail.

* **Mac app:** download `PaperVoice-mac.zip` from [Releases](https://github.com/papervoice-app/PaperVoice/releases/latest/download/PaperVoice-mac.zip), unzip it and move PaperVoice to Applications. It is not notarized, so the first launch needs [one extra step](docs/install-mac.md#the-mac-app); see [docs/install-mac.md](docs/install-mac.md#the-mac-app). Apple Silicon and macOS 26 or later.
* **From a Mac, to the phone:** [docs/install-mac.md](docs/install-mac.md). Use SideStore or AltStore, or build with Xcode and let the Mac renew the app over Wi-Fi.
* **Windows:** [docs/install-windows.md](docs/install-windows.md). Use SideStore, AltStore or Sideloadly.
* **Already have SideStore or AltStore?** Add this source, then tap **Get**:

  ```
  https://github.com/papervoice-app/PaperVoice/releases/latest/download/altstore-source.json
  ```

* **Requirements:** iOS or iPadOS 26 and a free Apple ID. Formula explanations, table summaries and on-device questions need Apple Intelligence; without it, formulas are read symbol by symbol and tables row by row.

> [!NOTE]
> A free Apple ID signs apps for 7 days. SideStore renews the signature on the phone, and AltStore renews it when AltServer runs on the same Wi-Fi. On a Mac, `make auto-deploy-install` adds a LaunchAgent that renews it and installs new commits from `main`. [docs/install.md](docs/install.md) lists the limits and fixes for common errors.

## Building

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) and Xcode 26 or later.

   ```console
   brew install xcodegen
   ```

2. Generate the project and build for the simulator.

   ```console
   make project
   make sim
   ```

3. Run the package tests.

   ```console
   swift test --parallel
   ```

> [!TIP]
> The PDF tests read sample papers from `~/Downloads/david_lo_top10_papers` and skip if it is missing. Set `PAPERVOICE_KOKORO_IT=1` to run the Kokoro model download test, and `PAPERVOICE_BOOKS_DIR=/path/to/books` to run the EPUB corpus test on your own books.

| Command | What it does |
|---|---|
| `make project` | Generate `App/PaperVoice.xcodeproj` |
| `make sim` | Build for the iOS Simulator |
| `make device` | Build and install on a connected or Wi-Fi-paired device |
| `make mac` | Build the Mac app and install it to /Applications |
| `make ipa` | Build an IPA, unsigned unless `DEVELOPMENT_TEAM` is set |
| `make icon` | Regenerate the app icon from `App/scripts/render-icon.py` |

Releases are built by GitHub Actions: push a `v*` tag and `.github/workflows/release.yml` publishes `PaperVoice.ipa`, the SideStore source and `PaperVoice-mac.zip`.

### Project layout

| Path | Contents |
|---|---|
| `Sources/PaperModel` | Document model and shared interfaces |
| `Sources/ArxivImport` | arXiv HTML (LaTeXML) to `Paper` |
| `Sources/PDFImport` | On-device PDF to `Paper`: columns, headers and footers, equations, tables, figures |
| `Sources/EPUBImport` | EPUB 2/3 to `Paper`: ZIP reader, OPF, table of contents, covers |
| `Sources/SpeechScript` | `Paper` to spoken sentences, LaTeX to words, abbreviations |
| `Sources/NeuralTTS` | Kokoro (FluidAudio, Core ML) and Apple voices |
| `Sources/PaperQA` | Chunking, BM25 retrieval, prompts and citations for questions |
| `Sources/Annotations` | Highlight anchors, search index (SQLite FTS5), Markdown export |
| `App/` | SwiftUI app, XcodeGen project, deploy, IPA, icon and release scripts |

The app icon is an Icon Composer file, `App/Resources/AppIcon.icon`, with three Liquid Glass layers. Open it in Icon Composer (Xcode > Open Developer Tool) to adjust the glass.

## Privacy

No accounts, analytics or ads. Your library stays on your device unless you pick a sync folder. PaperVoice uses the network to import from a link, look up similar papers, and download the voices and equation models you choose from Hugging Face.

Gemini is optional and needs your own API key. A saved key sends nothing from your papers by itself. Under Settings > AI Model you choose each use: Gemini as the answer engine sends the paper's text and your questions, Gemini as the equation reader sends images of the equations in your PDFs, and Sort topics with Gemini sends titles, authors and abstracts (or the first 1,500 characters). Details: [privacy policy](https://papervoice-app.github.io/privacy/).

## License

PaperVoice is released under the [Apache License 2.0](LICENSE) with one added condition: the code, docs and other files may not be used to train or fine-tune AI models, or to build datasets for that purpose. Redistributions and derivative works must keep the [NOTICE](NOTICE) file and credit "PaperVoice by Vijay A" with a link to this repository.
