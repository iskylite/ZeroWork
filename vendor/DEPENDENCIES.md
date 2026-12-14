# Vendored dependencies

## Zenit

- Upstream: https://github.com/version-next/zenit
- Revision: `9c1ba9bfea58210404e447b04b6ff25b6442f0ff`
- Package: `zenit` (`dev/zig-0.17.0`, complete source snapshot tracked by ZeroWork)
- Local patch revision: `note-native-editor-bridge+cell-wrap-1` (includes selection placement and rich-text IME composition fixes; upstream revision and license unchanged)
- Minimum Zig: `0.17.0`
- License: GPL-3.0-only (commercial alternative documented upstream)
- Canonical source files: `3511` (tracked sources plus declared working-tree additions)
- Canonical tracked-tree SHA-256: `7d9a5897b471284095f59a3d066b298ded88fb1b462b389691213d36408f2cb7`
- Hash algorithm: sort and deduplicate `git ls-files --cached --others --exclude-standard vendor/zenit`; for each path hash big-endian u64 path length, path relative to `vendor/zenit`, big-endian u64 content length, then raw content bytes
- Project decision: GPL-3.0-only use authorized for current development; distribution obligations remain active.

The upstream `LICENSE`, `LICENSING.md`, source, and package metadata are retained under `vendor/zenit/`. Do not update this tree without recording a new fixed revision and reviewing its license and build contract.

ZeroWork local patch `cell-wrap-1` opts Note Markdown tables into grapheme-safe soft lines sharing one source-aware geometry for painting, row heights, navigation, selection, accessibility and IME composition (including marked replacements spanning soft lines). It does not modify the Markdown source, upstream revision, build contract, toolchain or license.

The earlier Note bridge patch adds opt-in source-line decoration (vertical heading spacing, code backgrounds and folded rows), opt-in zero-height virtual rows that do not consume pool nodes, a right-side text gutter, and a readiness callback that retains unchanged native row paint and geometry while an asynchronous grammar revision is pending. Source bytes, IME, selection, wrapping and accessibility remain owned by the same Textarea. The local patch does not change the pinned upstream revision, license or toolchain.

The Note editor bridge is opt-in. It keeps the editable source and its UTF-8 ranges in the Textarea document while a host supplies rendered regions, structural cells and inline attachment geometry. Layout, caret, hit testing and accessibility share that geometry; ordinary Textarea callers do not enable the bridge. On macOS, the optional native projection borrows the active window's selected CoreText font without bypassing a per-range font policy. This is a local patch on the pinned upstream revision, not an upstream IME upgrade.

In live Markdown, Enter inserts a newline after a heading. Typing an ATX marker and a space on an empty line continues the numeric prefix of the nearest sibling heading within the current section. Lists and blockquotes continue through Enter. Complete Markdown syntax is projected on the active line, and AppKit anchors marked-text queries to the painted caret.

The embedded-view bridge can notify the host of a left press delivered inside the exposed native child, including when that child already owns focus. ZeroWork uses this callback to dismiss the Notes floating panel when the user clicks the web page.

The line-image patch lets Textarea hosts add textures at Markdown line offsets. The virtual list includes their heights when laying out text, placing the caret, hit testing and scrolling. Markdown remains the editable document. Text edits rebase unchanged image offsets before layout, retaining their textures and heights through insertions, deletions and history changes.

The live Markdown patch adds an opt-in Textarea presentation that shares the Markdown inline parser. Projected text and source UTF-8 offsets stay linked for wrapping, hit testing and caret placement. Live Markdown rows map their source ranges through edits and retain their nodes when wrapping, syntax context and decorations still match. The underlying document remains the input, clipboard, IME and undo authority. Existing default Textarea behavior, the upstream license and the Zig toolchain stay unchanged.

The Markdown code-block review patch requires a closing fence with the same marker and at least the opening fence length, without a trailing info string. Code rendering preserves internal and trailing blank rows and their source offsets. Parser and mounted-node regressions cover these cases.

The YIX patch regenerates seven checked-in Zig outputs for Alert, Checkbox, Radio, Switch, ControlShell and Progress. The regenerated headers and source map paths restore the standalone build's default code generation. The compiler output between those metadata lines is identical.

The overlay stack patch puts retained panels and portaled popovers in a shared window order. Open and pointer activation update the order, with nested popovers following their owner. Popovers may join a window-wide exclusion group.

The scoped dialog patch lets applications set a live modal owner and manage its bounds. Scoped backdrops restrict semantic actions and focus to their input boundary, while Escape and backdrop dismissal follow the focused or clicked dialog. Existing window-modal defaults, the upstream source revision, license and toolchain are unchanged.

The embedded-view input and accessibility patch lets a main-thread host register a direct native child of the owning Metal view. AppKit receives pointer events inside that child and keyboard events while its responder owns focus. After a pointer press transfers focus to the child, the host can clear its own logical focus. The host-key callback receives the registered window context, allowing the application to classify its configured shortcuts; modifier releases still reach the host, and the default Edit menu forwards native editing actions to the embedded responder. With no logical focus, Tab first reaches the application root's existing handlers, so handled Control-Tab shortcuts do not fall into ordinary focus traversal; unhandled Tab retains that traversal. The live registered native accessibility children join the virtual tree, with native focus and clipped hit testing, recursion protection and native overlay hit precedence. Detaching or hiding the child removes its accessibility subtree, restores Metal focus and prevents old pointer sequences from entering another surface. The upstream revision, license and toolchain are unchanged.

The traffic lights patch opens a Core Animation transaction only when the native titlebar or a window button needs a frame change. AppKit frame observers still correct geometry synchronously. The upstream revision, public API, license and toolchain are unchanged.

The Markdown inline patch recursively parses bold, italic and link labels with inherited styles, emitting ordered non-overlapping text spans. Inline code remains literal and retains emphasis plus its monospace font, foreground, background, padding and corner radius. Delimiter matching skips code and link destinations, and malformed nesting has bounded depth and search. Parser, allocation-failure and ZeroWork streaming/resize regressions cover these combinations. Upstream revision, public API, license and toolchain are unchanged.

The floating-shadow patch keeps glass surfaces’ outer shadows outside their own overflow clip, while clipping descendants at the rounded panel boundary. It covers plain and composited glass panels, including retained rendering. The public API, upstream revision, license and toolchain are unchanged.

The latest IME patch retains the native input context and first responder when the keyboard input source changes, including before the first composing key. Native input-pump regressions cover early and delayed source publication. Upstream revision, license and toolchain are unchanged.

The idle-canvas adaptation skips animated canvas repaint hooks while the node or an ancestor is `display:none`. Retained loading indicators resume when shown; completed or failed operations no longer keep hidden spinners repainting. This local guard changes neither the public API nor the upstream license/build contract.

The latest local patch adds an explicit macOS window hide API and restores those retained windows on Dock reopen when no window is visible. Hiding preserves the native window and application state; committed close and application quit keep their existing teardown. Upstream revision, license and toolchain are unchanged.

The preceding local patch preserves an active IME composition when AppKit publishes the changed input-source identifier after its first marked-text callback. A native input-pump regression covers retaining the first letter and input context across the next key. Upstream revision, license and toolchain are unchanged.

The preceding local patch adds an explicit `SelectProps.virtualize` option, allowing the font picker to use a scrollable virtual viewport below the automatic 200-option threshold. Upstream revision, license and toolchain are unchanged.

Select and Popover accept an optional placement boundary intersected with the window safe area. Bounded virtual Select menus size their scroll viewport to the space available inside that boundary.

Streaming texture uploads now advance a content revision used by retained layer and damage fingerprints; unversioned external textures conservatively disable enclosing retained caches. This keeps KVM frames current without changing the upstream revision, toolchain or license.

Latest local patch adds `Node.setTextFixedBounds` for absolute, fixed-pixel, single-line leaf text: content still invalidates shaping/paint while unchanged bounds avoid layout and hit-index rebuilding. Other sizing modes retain ordinary invalidation. Settled hidden branches skip repeated layout/paint work, with dirty and tree-structure changes invalidating that shortcut. Select replaces its 64-option selection mask with dynamic storage, virtualizes more than 200 options, and exposes reactive `option_style` for eager and reused rows; keyboard, accessibility, controlled selection and allocation-failure cleanup are covered by targeted regressions. No toolchain or license changes.

Interaction dirty generation now advances only when the relevant bit actually changes. Repeated marks and clean hidden/runtime clears preserve the existing observation memo across windows, while real geometry, event semantics, reveal and membership changes still invalidate it. No new cross-frame cache or skipped registry update is introduced.

The preceding local patch exposes the existing monotonic node-tree structure revision through `Node.treeStructureRevision()`. ZeroWork uses it to invalidate its retained material-surface index after append/detach/reorder without scanning the entire tree every frame. It does not change node lifetime, layout, rendering or toolchain semantics.

The preceding local patch gives both ScrollArea scrollbar thumbs a grab cursor and capture-scoped grabbing cursor, including when the pointer leaves the thumb. Capture release restores the cursor of the underlying target. No API, toolchain or license changes.

The preceding local patch maps diagonal resize shapes to public AppKit frame resize cursors on macOS 15 and later, with cached rotated system resize artwork on macOS 14. Native cursor coverage checks both diagonal images, centered hotspots, drag hands, axis resizing and reset. No API, toolchain or license changes.

The preceding local patch handles titlebar blank-area double clicks in the shared native event pump with AppKit zoom/restore. Published control hits and native buttons retain ownership, action gaps use live hit testing, and fullscreen/transition states cannot zoom or drag. Native regression coverage verifies restore geometry and sibling-window isolation. No API, toolchain or license changes.

The preceding local patch gives an explicitly registered native panel ownership of this application's keyboard events until submit, cancel or expiry. Only the opt-in panel receives AppKit responder delivery; other windows retain the existing Metal dispatcher. The panel is weakly held, a second live claimant is rejected, and releasing an old panel cannot clear another owner. The real secure collector keeps SecureEventInput and NSWindowSharingNone. No toolchain or license changes.

The preceding local patch adds `Cx.trimIdleRenderCapacity` for idle windows: it releases spare display-item capacity, defers arena shrinking until the normal frame boundary, and preserves live replay payloads and reusable font/GPU caches. Frame and display-list scratch use page-backed allocation. Opt-in frame profiling also attributes after-layout callbacks and renderer setup/text warming; formal builds retain the existing automation boundary.

The preceding local patch drains continuous native mouse-drag motion in the same bounded event batch as hover motion, preventing one rendered frame per queued drag position. Button, key and text boundaries retain native order. No API, toolchain or license changes.

The preceding local patch synchronizes single-line input caret, selection and hit testing with the inherited font size and weight used by rendering, including explicitly selected font families, monospace and italic faces. Multiline editable rows pin the font size, weight and line height used by caret measurement; wrapping and virtual row pitch follow programmatic metric changes. No API, toolchain or license changes.

The previous local patch keeps placeholders visually neutral for required-but-empty inputs; existing mouse-move hit-count accounting before drag callbacks is retained. No API, toolchain or license changes.

Local adaptations are included in the canonical hash: optional independent Select dropdown width and positioning (existing defaults preserved), bounded/wrapping Tooltip content through public optional properties (defaults preserve the existing API and behavior), native close confirmation/commit/completion and IME handling, scoped theme replay for detached retained panels, rendering and hit-test fixes, idle interaction-geometry drainage, material subtree cache ranges, safe focus cleanup, legacy hidden-control window configuration, fixed ASCII grid positioning for explicitly configured terminal faces, and the compile-time automation boundary that removes all process environment overrides from formal macOS App builds. The upstream repository metadata is not required for building this snapshot. The local timer cleanup adaptation retains timer storage until scope, node, and state owners have released their callbacks. Run `python3 scripts/verify_vendor_zenit.py` to verify the exact vendored tree.

Terminal acceptance additionally extends only the compile-time test Harness: mouse requests can specify left/middle/right buttons and key names resolve the existing KeyCode enum, allowing F1–F12 and editing keys through the production dispatcher. No VT injection or screen-state override is added; formal builds retain their existing automation boundary. No toolchain or license changes.

The resource-scheduling patch combines frame-local z-order/cache-boundary preparation and promoted-layer descendant synchronization, and removes repeated subtree searches when advancing hidden animations. Popover/Tooltip register an overlay layer only while open or exiting; closing releases the registration while preserving reusable content and Scope. Display-list buffers consistently use their owning allocator, including BulkQuad insertions. These changes preserve rendering, focus, animation, lifetime and public API contracts; no cross-frame cache or UI worker-thread access is introduced.

## Ghostty VT

- Upstream: https://github.com/ghostty-org/ghostty
- Vendored revision: `af7fd981e4d9c2af8ab897f5ce86afb982e4e546` (`zig-0.17`)
- Module: `ghostty-vt`; minimum Zig: `0.17.0`; license: MIT.
- ZeroWork uses the public C ABI in `include/ghostty/vt.h` and the pinned
  `libghostty-vt.a` as its sole VT engine. `build.zig` links this archive for the
  application and the consumer tests; the full Ghostty GUI is not a dependency.
- This is a VT consumer snapshot: full-App icons in `images/` and
  `macos/Assets.xcassets/`, and font binaries in `src/font/res/` are omitted.
  These paths are included in upstream `src/build/GhosttyDist.zig`'s
  `lib_vt_excludes`, which identifies resources not needed to build or test VT.
- VT sources, C headers, the static archive, terminal test fixtures and license
  texts are retained. Font attribution and OFL/MIT/BSD notices remain under
  `src/font/res/`; ZeroWork's UI fonts remain under `docs/UI_V3/assets/fonts/`.
- To rebuild VT from upstream sources, use the fixed dependencies declared in
  its `build.zig.zon` and the `-Demit-lib-vt` build mode. Full Ghostty App and
  font-renderer builds require restoring the omitted upstream resources.
  Dependency hash checks must remain enabled when resolving its packages.

Local patch `2026-11-05-erase-display-refs` invalidates C tracked grid
references left in the active area after an unprotected ED2, and history
references before ED3 removes scrollback. References
moved into scrollback by prompt-aware clearing remain valid. This prevents
builtin command cards from reappearing over a cleared terminal, including
cards anchored at the first prompt. Rebuild the pinned static archive with
`zig build -Demit-lib-vt=true -Demit-xcframework=false -Doptimize=ReleaseFast`.

## Planned SSH dependencies

### libssh2

- Tag: `libssh2-1.11.1`
- Revision: `a312b43325e3383c865a87bb1d26cb52e3292641`
- License: BSD-3-Clause
- Status: verified official `libssh2-1.11.1.tar.xz` archive vendored under `vendor/libssh2/`.
- Official archive SHA-256: `9954cb54c4f548198a7cbebad248bdc87dd64bd26185708a294b2b50771e3769`

Local patch `2026-10-27-independent-forward-opens` adds ZeroWork's opaque
direct-tcpip open contexts in `src/channel.c`, and keeps replies for other
channels queued while matching a response in `src/packet.c`. Each pending target retains its
own channel-open/reply state; the transport, native channel registry and IO
thread remain shared. This prevents an unresponsive target from blocking other
forwarding targets or RTT samples. Context buffers remain owned until native
completion or the parent Session's actual release. The upstream revision,
crypto backend and license are unchanged; `scripts/build_ssh_deps.sh` rebuilds
the patched source into the static library.

Local patch `2026-10-28-channel-close-reply` keeps `_libssh2_channel_close`
reading after unrelated positive packet results until the matching channel's
CLOSE arrives or transport IO would block. An EOF or a sibling's data packet
must not be treated as the close acknowledgement and release ownership early.
The delayed-close RTT fixture covers this together with preserving the measured
RTT while native cleanup is still pending.

Local patch `2026-10-28-bounded-channel-dispatch` caps each channel
read/write/forward-accept input drain and close-acknowledgement drain at 32
transport packets. At the limit it yields EAGAIN, retaining queued packets
and the pending close state. A continuously readable sibling cannot monopolize
the shared IO owner. `scripts/test_ssh_native.sh` feeds an endless stream of
valid IGNORE packets through these native entry points and verifies bounded
return without falsely acknowledging close. A read-only native write-state query
distinguishes a pinned send from a zero-window wait, allowing cancelled forwards
to close without waiting for the peer to grant more data window. The production mixed-load fixture
is `e2e/ssh_mixed_load.py` (PTY + SFTP + 16 forwarded channels, delayed close).

Local patch `2026-10-28-ssh-hardening`:

- Backports the READLINK/REALPATH string-length bound from upstream
  [2dae3024897e1898d389835151f4e9606227721d](https://github.com/libssh2/libssh2/commit/2dae3024897e1898d389835151f4e9606227721d)
  into the existing 1.11.1 parser (its minimum packet-size guard is retained).
- Backports the full-packet cipher length bound from upstream
  [97acf3dfda80c91c3a8c9f2372546301d4a1a7a8](https://github.com/libssh2/libssh2/commit/97acf3dfda80c91c3a8c9f2372546301d4a1a7a8).
- Corrects the Mbed TLS cipher encrypt/decrypt direction and disables its PKCS#7 padding for SSH CBC, which already has protocol
  padding; rejects any cipher output length different from the input buffer.
  This local correction is covered by NIST CBC known-answer/segmented roundtrip and actual
  loopback CBC-only negotiation, as well as normal CTR peers.
- Exposes a read-only authenticated packet sequence accessor to the owning
  worker for liveness detection. No payload, new crypto backend or library
  replacement is introduced.

`scripts/build_ssh_deps.sh` writes an ignored local receipt binding vendored
source content, build scripts, compiler/SDK, environment options, generated
configuration and both static archives. Every application/test/runner link
against SSH depends on `scripts/verify_ssh_deps.py`; stale or missing artifacts
fail with a rebuild instruction. `zig build verify-ssh-deps` checks explicitly.

### Mbed TLS

- Tag: `v3.6.7` / release `mbedtls-3.6.7`
- Revision: `068ff080b369adfac81509f9b57b2afabaf82dc5`
- Official archive SHA-256: `a7e8bcbec0e6f761b4af24f25677626b35f762f68eef79c08677a363212d11f6`
- License choice: Apache-2.0
- Status: verified official `mbedtls-3.6.7.tar.bz2` archive vendored under `vendor/mbedtls/`.

## MCP JSON Schema

MCP schema validation embeds Ajv 8.20.0 and ajv-formats 3.0.1 (MIT) and their pinned JavaScript runtime
dependencies in `src/ai/vendor/mcp_schema.js`. The app executes it using the
system JavaScriptCore framework, without Node/npm or remote code downloads.
Sources, exact dependency versions, regeneration instructions and bundled
license notices are in `vendor/mcp-json-schema/`. Packaging copies those
notices into `Contents/Resources/MCP-JSON-Schema-Licenses`.
