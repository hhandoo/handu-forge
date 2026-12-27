# Interface design

handuFORGE shares its design language with handuLINK: graphite surfaces, one gold, IBM Plex, hairlines instead of shadows. The tokens are in `packages/design_system/lib/src/tokens.dart`, Material's components are mapped onto them in `theme.dart`, and the shared widgets are in `src/widgets`. A screen uses those and has no colours, sizes or fonts of its own.

## Colour

Read with `context.hds`. Dark / light.

| Token | Dark | Light | Use |
| --- | --- | --- | --- |
| `canvas` | 121214 | F7F7F8 | the page |
| `panel`, `panelAlt`, `chrome` | 17171A | FFFFFF | panels, cards, title bar, sidebar, status bar |
| `popover` | 1C1C20 | FFFFFF | dialogs, menus, toasts, tooltips |
| `selection` | 212126 | EFEFF1 | selected rows; a neutral fill with a gold marker |
| `hover`, `chromeHover` | 26262B, 1C1C20 | EAEAED, F4F4F6 | under the pointer |
| `border` | 2C2C32 | DEDEE2 | hairlines |
| `borderInput` | 33333A | D4D4D9 | the edge of outline buttons, chips, grid headers |
| `borderStrong` | 6B6B74 | 85858D | the outline of a field, checkbox or switch (3:1) |
| `text` | ECECEE | 18181B | text |
| `textMuted`, `textSubtle` | 9A9AA3 | 5F5F68 | quiet text; there is one quiet level |
| `accent` | E0B354 | 8A6412 | gold as text, icon or 2 px marker |
| `accentFill`, `onAccentFill` | C9962B, 1A1405 | the same | a gold shape and the ink on it |
| `focusRing` | E2B85E | 291D05 | keyboard focus |
| `textSelection` | 34343C | D6D6DC | selected text |
| `success`, `warning`, `danger`, `info` | 4CC38A, F0A92E, FF6369, 70B8FF | 146C44, 8F5300, B42318, 1D5FC2 | states, as text, icon or dot |
| `dangerFill` | D92D20 | the same | a destructive button, with white |

- **Two golds.** `accentFill` is 2.2 to 2.7:1 on the light surfaces, so it is only ever a shape that carries ink or a thumb: the primary button, a switch, a checkbox. Anything thin or written uses `accent`.
- **State colours mean state only.** "Connected" is `success`, not gold.
- Colour is never the only sign: a dot has a word beside it or a `semanticsLabel`.

### Contrast

`test/contrast_test.dart` checks every pair: 4.5:1 for text, 3:1 for the focus ring and field outlines, on every surface. Its accepted exceptions, and the rule that makes each harmless:

| Pair | Ratio | Rule |
| --- | --- | --- |
| light `accent` on `hover` | 4.47 | hovered text is in `text`; an icon needs 3:1 |
| dark `borderStrong` on `hover` | 2.85 | no field is drawn on a hovered surface |
| SQL comments, and light numbers, while selected | 3.84 to 4.29 | a fainter selection could not be seen |

A `StatusBadge` paints its tint over the panel colour, not over the row, so a hovered or selected row does not change it.

## Type

IBM Plex Sans for the interface and IBM Plex Mono (`context.mono`) for data, code, paths and versions. Both ship with the app; `HdsFonts` names the system fonts used for characters Plex lacks. Build a style with `HdsFonts.sansStyle` or `monoStyle`, never with `package:`, which would break those fallbacks.

| `HdsType` | px | Use |
| --- | --- | --- |
| `chip` | 11 | badges, chips, key hints |
| `caption`, `small` | 12 | labels, second lines, status bar |
| `data` | 13 | grids and code snippets, mono only |
| `body`, `title` | 14 | text; section titles in w600 |
| `bodyLarge` | 16 | dialog titles |
| `headline` | 18 | page titles |
| `display` | 24 | rare large numbers |

Weights 400, 500 and 600. No tracked text and no capitals for effect.

Material reads some text styles itself: `textTheme.bodyLarge` is what is typed into a `TextField` and `textTheme.titleMedium` is what a `DropdownButton` shows. Both are therefore plain 14 px body text. A section title is `titleSmall`, a page title `titleLarge`.

## Space, size, shape

| `HdsSpace` | px | handuLINK's name |
| --- | --- | --- |
| `xxs` | 2 | xxs |
| `xs` | 4 | xs |
| `sm` | 6 | none; between an icon and its label |
| `md` | 8 | sm |
| `lg` | 12 | md |
| `xl` | 16 | lg |
| `xxl` | 24 | xl |
| `xxxl` | 32 | none |

`HdsSize` holds what must line up: title bar 44, toolbar 40, panel header 32, controls 30, icon buttons and grid rows 28, status bar 26, sidebar 232 or 56. Icons are 14 in rows (`iconSm`), 16 in buttons (`iconMd`), 18 beside a page title (`iconLg`), 22 in an empty state (`iconEmpty`). Pointer targets are at least 24 px.

`HdsRadius`: 4 for chips, 6 for controls, menus and cards, 8 for tiles, 10 for dialogs. Only dialogs, menus and toasts have a shadow.

## Components

| Need | Use |
| --- | --- |
| The one main action of a region | `FilledButton` or `ToolbarButton(primary: true)` |
| Another action | `OutlinedButton`; quiet: `TextButton` |
| Deleting or discarding | `FilledButton(style: HdsButtons.destructive(context))` |
| An icon-only action | `ToolbarIconButton`, always with a tooltip |
| A row, tile or tab to press | `HdsPressable` (`marker: true` for navigation), not a bare `InkWell` or `GestureDetector` |
| A labelled control | `HdsField`: label above, help or error below, `trailing` for "Browse" |
| A dropdown outside `HdsField` | `HdsDropdownHeight` around it, so it is as high as a text field |
| A dialog | `HdsDialog` in `showDialog`: 420, 440 or 520 wide |
| Something that just happened | `HdsToast` through `HdsToastHost` |
| A page's title row | `WorkspaceHeader` |
| A section of a page | `SectionCard`; `framed: true` only where it must stand apart |
| A panel's title, a group in a list | `PanelHeader`, `HdsSectionLabel` |
| Switching views in a panel | `HdsViewTabs`; open documents: `DocumentTabStrip` |
| A state | `StatusBadge`, `HdsDot` |
| A shortcut | `KeyHint` |
| Nothing to show yet | `EmptyState`, first action filled |
| Waiting | `HdsLoadingView`, `HdsActivityBar`, `LongOperationPanel` with Cancel |

## Rules

- One gold action per region. Cancel and Close are quiet.
- A button names what it does: "Create project", not "OK".
- Sentence case everywhere, US spelling in visible text.
- Facts are not joined with middle dots or spaced dashes. Use a second line, a second column, or a comma. The status bar separates its items with space.
- Every control can be reached and used with the keyboard and shows the 2 px ring while it has the focus. In a row of tabs, Tab reaches the active one and the arrow keys switch.
- Motion only answers the user. Every implicit animation passes its duration through `HdsMotion.of`, which gives zero with reduced motion. The spinner keeps turning, because without it nothing would show that the app is working.
- No network image, font or icon.
- `apps/desktop/test/style_literals_test.dart` fails when the app's code writes its own colour, size, weight, font, corner, capitals or middle dot. An exception goes into its allow-list with a reason.

## Adding a token

1. Look for an existing one with the same meaning, not the same colour.
2. Add the field to `HdsColors`: the constructor, `dark`, `light`, `copyWith`, `lerp` and `_all` (equality and hash). A field missing from `lerp` makes the colour jump when the theme changes.
3. Say in its doc comment what it is for and what it must not be used for.
4. Add its pairs to `test/contrast_test.dart`, and a row to the table above.

After an intended visual change, regenerate the golden images on Linux with `flutter test --update-goldens test/golden_test.dart` and look at each one before committing it.
