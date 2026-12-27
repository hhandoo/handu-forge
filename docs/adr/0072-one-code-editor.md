# ADR-0072: One code editor on Flutter's text field

- **Status:** Accepted
- **Date:** 2026-12-26
- **Extends:** [ADR-0016](0016-sql-studio.md)

## Context

SQL Studio had line numbers and colors of its own, and notebook cells had neither. Undo in a cell was lost when it was scrolled away, because Flutter keeps the history in the state of the field.

## Decision

- **`packages/code_editor` is the one editor**, for notebook cells and, below `sql_editor`, for SQL Studio. It depends only on `design_system`.
- **It is built on Flutter's `TextField`.** Input methods, selection and accessibility come from the framework. `re_editor` was not taken because it replaces the text input, and these would have to be proved again on three systems.
- **No folding inside the text.** The spans of a text field must be as long as its text. Whole cells can be collapsed.
- **Typing rules** (indentation, brackets, quotes) go through an input formatter that is idle while an input method composes and during undo.
- **The undo history belongs to the text**, not to the field. It keeps differences: typing is grouped by words, what an input method composes is one step, and each text keeps up to 1,000 steps or 4 million characters.
- **Tab indents and Escape leaves the editor**, so the keyboard is never trapped.
- **Find in notebooks** runs a regular expression in an isolate that is stopped after one second, because Dart cannot interrupt one.

## Consequences

- After a jump of more than half a window in a long text the numbers can appear one frame late.
- At most 2,000 matches are highlighted in one cell. All are counted and replaced.
- Real input methods and screen readers were not tried, only simulated input.
