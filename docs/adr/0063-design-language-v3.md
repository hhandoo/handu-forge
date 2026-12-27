# ADR-0063: Design language v3, shared with handuLINK

- **Status:** Accepted
- **Date:** 2026-12-25
- **Supersedes:** [ADR-0058](0058-design-language-v2.md) and the font part of [ADR-0018](0018-enterprise-design-system.md). Corrects the wordmark of [ADR-0055](0055-rename-to-handuforge.md).

## Context

handuFORGE and handuLINK are products of one owner and looked unrelated. handuLINK's look is the reference the owner chose. The app also had many sizes, colours and dialogs made in place.

## Decision

- **Tokens.** Graphite surfaces, one gold, hairlines instead of shadows. Colours are in `HdsColors` and read with `context.hds`. Only dialogs, menus and toasts have a shadow.
- **Two golds.** `accentFill` for shapes that carry ink, `accent` for text, icons and markers, because the fill reaches only 2.2 to 2.7:1 on light surfaces. Selection is a neutral fill with a gold marker. State colours mean state only.
- **Type.** IBM Plex Sans and Mono instead of Inter and JetBrains Mono. 14 px text, 12 px small text, 11 px chips, and 13 px mono for grids and code. No capitals or letter spacing for effect. The wordmark is plain text in one colour.
- **Contrast.** `packages/design_system/test/contrast_test.dart` checks every pair. Accepted exceptions are listed by name, and an exception that is no longer needed fails the test.
- **Shared widgets.** Screens use the widgets of `packages/design_system`. `apps/desktop/test/style_literals_test.dart` fails on colours, sizes, weights, fonts, corners, capitals and middle dots written in the app's own code. Its allow-list gives a reason for each entry, and an entry nobody uses fails too.
- **Icons.** Made by `scripts/brand/make_icons.py` from the 512 px master, with the logo at 0.92 of the canvas (macOS 0.77, Android foreground 61 of 108 dp; the 16 px Linux and Windows icons fill it). The small images of the owner's package are not used: they have no margin, so the logo would change size between resolutions.
- **Words.** US spelling in the interface: catalog, canceled, color.

`docs/DESIGN.md` is the working guide.

## Consequences

- Every golden picture was made again and looked at.
- The look was checked on Linux only. The fallback fonts and the icons were not seen on Windows, macOS or phones.
