# Documents, editors and AI

One library stack serves two kinds of host. Standalone applications open one
or a few kinds in classic windows: [fortoffice](https://github.com/lazy-fortran/fortoffice)
for Word, LaTeX and Typst pages, sheets and slides,
[fortedit](https://github.com/lazy-fortran/fortedit) (`fed`) for source, local
and in the terminal, and [fortphoto](https://github.com/lazy-fortran/fortphoto)
for photos. FortShell hosts every kind document-centrically on its canvas. AI
works the same way in all of them: point at a target, type or speak a request,
review a proposal, apply it. [design.md](design.md) describes FortShell itself.

## Layers

| Layer | Contents | Runs without UI |
|---|---|---|
| Engine | One file format: model, typed edit operations, AI context and proposals, rendering, map between rendered objects and source | yes (CLI, MCP server, tests) |
| Kind | An engine plus its FortUI view | no |
| Host | Opens files, arranges kinds, binds the kinds' commands, invokes AI: the standalone applications and FortShell | no |

The registry of artifact kinds, which design.md places in FortShell's core,
lives in the library forthost, so that every host shares it. A kind declares
its commands in FortUI's registry and binds no keys or gestures, as Slopshell's
kinds had no gesture model of their own. Standalone hosts bind the commands to
menus, toolbars and shortcuts. FortShell binds them to typing, voice, pen and
a command palette, without chrome. All hosts draw pages through FortUI's
`page_view`.

## Engine and kind interface

```fortran
type, abstract :: engine_t
contains
    procedure(open_i),     deferred :: open        ! file -> document
    procedure(save_i),     deferred :: save
    procedure(context_i),  deferred :: context     ! target -> text with anchors
    procedure(ops_i),      deferred :: operations  ! typed edits it accepts
    procedure(propose_i),  deferred :: propose     ! edits -> proposal and diff
    procedure(apply_i),    deferred :: apply       ! chosen hunks, one undo step
end type

type, abstract, extends(engine_t) :: kind_t
contains
    procedure(view_i),     deferred :: view        ! draws one FortUI frame
end type
```

A target is whatever the user points at: a source span, a page region, a cell
range, a slide, or strokes enclosed by a lasso. `context` returns its content as
text with anchors back into the document, so a model never reads screenshots of
a document that has a source. `operations` lists the edits that a model may
request, for example patching a span, setting a cell or inserting a slide. A
hunk is one contiguous change within a proposal. Each kind shows proposals in
its own diff: text diff, Word tracked changes, cell diff, page before and after.

## Repositories

| Repository | Layer | Contents |
|---|---|---|
| [fortui](https://github.com/lazy-fortran/fortui) | Foundation | Semantic UI with desktop, terminal and browser backends, commands and key maps |
| [forthost](https://github.com/lazy-fortran/forthost) | Foundation | Kind registry, proposals, extension host, intent capture by key, pen and voice, model routing, ACP client, MCP server generated from an engine's operations |
| [forthost-extensions](https://github.com/lazy-fortran/forthost-extensions) | Extensions | Language support, preview, modal editing, agents, themes, for both hosts |
| [fortedit](https://github.com/lazy-fortran/fortedit) | Kind and host | Code kind: buffer, code view, language servers. Command `fed`. |
| [tx](https://github.com/lazy-fortran/tx) | Engine | LaTeX, Markdown and Typst to pages with source spans |
| [fortooxml](https://github.com/lazy-fortran/fortooxml) | Engine | docx and xlsx packages read and patched without loss |
| [fortsheet](https://github.com/lazy-fortran/fortsheet) | Engine | Cells, formulas, recalculation, CSV and xlsx |
| [fortink](https://github.com/lazy-fortran/fortink) | Engine | Strokes and ink layers |
| [fortoffice](https://github.com/lazy-fortran/fortoffice) | Kinds and host | docx, WYSIWYM page, sheet and slide kinds, and the `fortoffice` application |
| [fortphoto](https://github.com/lazy-fortran/fortphoto) | Kind and host | Photo kind with its edit list, and the `fortphoto` application |
| fortshell | Host | Every kind on one canvas or in a single-document window, ink on every page, conversation history, background jobs |

```mermaid
flowchart BT
    UI[fortui] --> H[forthost]
    H --> E[fortedit]
    H --> O[fortoffice]
    E --> O
    TX[tx] --> O
    OX[fortooxml] --> S[fortsheet] --> O
    INK[fortink] --> O
    INK --> SH
    E --> SH[fortshell]
    O --> SH
    H --> PH[fortphoto] --> SH
```

Arrows point from a dependency to its user, and none points back. fortui's own
dependencies are left out. Extensions have no build dependency: they speak
forthost's protocol, and a host compiles in the built-in ones it lists.

## WYSIWYM kinds and fortedit

WYSIWYM (what you see is what you mean) editing changes the rendered page while
the source stays canonical. These page views are not fortedit extensions.
fortedit shows a read-only preview from forthost-extensions on the desktop,
drawn by FortUI's `page_view` and scrolled in step with the source. fortoffice's
page kind embeds fortedit's code view as its source pane instead. A `.typ` file
then opens with source and editable page side by side in `fortoffice` or in
FortShell, or in fortedit with source and preview. Two facts force this split:

1. Typing into the page must reach the buffer and the typesetter within one
   frame, which an extension behind a pipe cannot do.
2. A spreadsheet or a Word file is not a text buffer, so hosting it would turn
   fortedit's core into an office core.

| Format | Canonical form | Editing |
|---|---|---|
| LaTeX, Typst, Markdown | Source | The page is derived. The typesetter maps page boxes to source spans, typing in the page patches the span, only the changed paragraph is set again. Formulas are edited structurally and written back as source math. |
| Slides | Typst source with labelled slides | As above, plus ink anchored to the slide label and live regions (design.md) |
| docx | The file | Only touched paragraphs and runs change, every other XML part stays byte-identical. Undecided proposals are saved as Word tracked changes. |
| xlsx | The file | Cell edits patch the sheet XML, formulas recalculate in fortsheet, styles and unknown parts stay byte-identical |

Engines and kinds that FortShell uses must also build for wasm, because
FortShell runs in the browser.

## AI in every host

forthost gives both hosts the same interaction:

- **Invocation:** select or point, then a key, a spoken request or pen writing.
  There is no chat panel.
- **Proposals:** reviewed per hunk before anything applies.
- **Models:** chosen by the document's privacy tier (public, internal,
  confidential), with local models only for confidential documents.
- **Agents:** agent processes such as Claude Code or Codex connect through ACP.
  Every engine is also an MCP server, so an agent edits any document headless
  through the same operations the UI uses.

| Capability | fortedit, FortShell window | FortShell canvas |
|---|---|---|
| Prompt at a target, proposal review, push-to-talk | yes | yes |
| Conversation history and background jobs | no | yes |
| Context across several open documents | no | yes |
| Typing on an empty canvas starts a prompt, listening without push-to-talk | no | yes |

## Voice

- **Capture:** push-to-talk on every host (hold a key, tap with pen or finger),
  with voice activity detection to end an utterance. Microphone capture becomes
  a FortUI platform service.
- **Recognition:** streaming speech recognition on a local model endpoint.
- **Deixis:** the pointer, pen or cursor position during speech is the target,
  so "shorten this paragraph" needs no selection.
- **Dictation and requests:** a classifier separates the two. Dictation inserts
  text, a request becomes a proposal.
- **Formulas:** a spoken formula is inserted as math in the document's source
  format, set at once and can be inked over.
- **Speech output** is off by default and kept for short answers.

## Delivery order

1. forthost with the kind registry and proposals, first used by fortedit for
   text proposals.
2. Page kind with source map behind the typesetter interface of design.md,
   the Typst compiler first and tx once it runs the decks.
3. FortShell hosts the code, page and slide kinds and adds voice.
4. fortsheet and xlsx patching.
5. docx patching with tracked changes.

Each repository's PLAN.md holds its milestones. Until a format has an engine,
its content reaches models as Markdown converted from the file, without
write-back.

## Open

- Whether a tx docx reader or fortooxml owns the docx content tree.
- tx in wasm, which needs a rendering path without Cairo, FreeType and
  HarfBuzz, starting from tx's SVG backend (design.md).
