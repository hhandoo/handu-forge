# Data Modeler

Design tables and relationships, check them, generate DDL, and import a schema from a connected database. Decision records: [ADR-0014](../adr/0014-data-modeler.md), [ADR-0070](../adr/0070-model-format-2-and-native-types.md).

## Pieces

| Layer | Where | Role |
| --- | --- | --- |
| Engine | `crates/modeler` (`hds-modeler`) | Document format, types and dialects, validation, DDL, comparison, import and refresh, conversion, text export, suggestions, M:N resolution, auto layout, model files |
| Bridge | `crates/bridge/src/api/modeler.rs` | JSON in, JSON or DTOs out. The models folder is the open project's `models/` |
| App | `apps/desktop/lib/src/modeler/` | `ModelDoc` (Dart mirror), `ModelerController` (selection, undo/redo, autosave, debounced validation), canvas, inspector, dialogs |

## Model document (`models/<id>.hdm.json`)

A model is written in the lowest format version that holds it. Format 1, below, is as earlier versions wrote it. Format 2 adds, where a model uses them:

- on a column: `native` (the dialect its type is spelled in), `identity`, `stored`, `collation`, `on_update`;
- on a table: `uniques`, `indexes`, `checks` and `notes` (what an import found and the model cannot hold).

The first save in format 2 puts a copy of the file into the history as `before-format-2-<time>.hdm.json`. An older app refuses a format 2 file and does not change it. The app keeps fields it does not know, at every level. Files over 128 MiB are neither read nor written.

```json
{
  "format_version": 1,
  "id": "m3f2a…",
  "name": "Shop",
  "description": "",
  "kind": "physical",
  "dialect": "postgres",
  "entities": [
    {
      "id": "e1", "name": "customers", "schema": "public", "role": "dimension", "description": "",
      "position": { "x": 32.0, "y": 32.0 },
      "columns": [
        { "id": "e1c1", "name": "id", "data_type": "bigint", "nullable": false, "primary_key": true,
          "unique": false, "default_value": null, "expression": null, "description": "" }
      ]
    }
  ],
  "relationships": [
    { "id": "r1", "name": "", "parent": "e1", "child": "e2", "cardinality": "one_to_many",
      "columns": [ { "parent": "e1c1", "child": "e2c2" } ], "on_delete": "cascade" }
  ]
}
```

- A relationship's **parent** is the referenced ("one") side. The **child** holds the foreign key.
- Many-to-many relationships have no column pairs. They are allowed in logical models and must be resolved into a bridge table before DDL can be generated. Resolving creates a `<parent>_<child>` table with role `bridge`, a composite primary key, and two one-to-many relationships with `ON DELETE CASCADE`.
- `kind` is `logical` or `physical`. `role` is `table`, `fact`, `dimension` or `bridge`.
- A column's type is portable or native.
  - **Portable:** `integer`, `bigint`, `smallint`, `decimal(p,s)`, `real`, `double`, `varchar(n)`, `char(n)`, `text`, `boolean`, `date`, `time`, `timestamp`, `timestamptz`, `uuid`, `json`, `blob`. Each dialect spells them its own way (`types.rs`).
  - **Native:** the exact spelling of one database, as an import reads it (`int unsigned`, `enum('a','b')`, `STRUCT(…)`). It is written unchanged for that database. For another one it is translated, with a warning about what is lost. If there is nothing like it, there is no DDL until another type is chosen. The inspector shows the spelling under the type.
  - Every type is parsed, so it cannot carry other SQL such as DuckDB's `ALTER COLUMN … TYPE … USING other_column`. A type the parser refuses, for example an enum value with `;` or a backslash, stops DDL and comparison of the whole model.
- Defaults and calculated-column expressions are pasted into DDL as written, so they must be one expression: no `;`, comments, backslashes, `$`, `E'…'`, comma outside parentheses, or unbalanced `[…]`, and every quote and quoted name must be closed as each of DuckDB, PostgreSQL, MySQL and SQLite reads it (SQLite reads `[x` as the start of a name that would run into the next column's definition).

History lives in `models/.history/<id>/`. It holds "save version" snapshots, each named by a timestamp and carrying its label, and deleted models. Restoring a version loads it into the editor as an undoable edit. Saving over a file that cannot be read as a model, for example one with the marks of a Git conflict, or that holds another model, keeps that file as `<id>.unreadable-<time>.json`.

## Validation codes

Errors block DDL:
- `duplicate_id`, `invalid_name`, `duplicate_table`, `no_columns`, `duplicate_column`, `invalid_type`, `type_not_available`, `invalid_collation`;
- `invalid_default`, `invalid_expression`, `invalid_on_update`, `invalid_check`, `invalid_key_columns`;
- `calculated_key`, `calculated_default`, `calculated_identity`, `identity_not_key`;
- `dangling_relationship`, `unresolved_many_to_many` (physical models), `no_join_columns`, `calculated_foreign_key`, `parent_not_key`;
- `foreign_key_cycle` and `duckdb_on_delete` (DuckDB only: its foreign keys support neither cycles nor `ON DELETE CASCADE`/`SET NULL`), `on_delete_not_available`, `on_update_not_available`.

Warnings: `no_primary_key`, `nullable_key`, `type_mismatch`, `type_conversion`, `not_in_dialect`, `sequence_missing`, `comment_cut`.

## DDL

- Tables are created parents first.
- On PostgreSQL and MySQL, foreign keys that form a cycle are added afterwards with `ALTER TABLE … ADD CONSTRAINT`. SQLite keeps them inline, since it checks keys only on writes. DuckDB refuses cycles, because it cannot add foreign keys later.
- Calculated columns use `GENERATED ALWAYS AS (…)` with `STORED` or `VIRTUAL` as the model says; without it `STORED`, and `VIRTUAL` on DuckDB.
- What differs between dialects is data in `dialect.rs`: quoting, longest name, which foreign key actions exist, how columns are changed, numbered and described.
- Constraint and index names are given in one place, so each is unique and within the longest name the database allows, counted in bytes or characters as it does.
- One-to-one relationships make the child's foreign key `UNIQUE`.
- Generated scripts only create. Applying one runs it through `executeOnConnection` on an open, non-read-only connection after a confirmation that names the target. If a table already exists, the script stops with that database's error. To change existing tables, use **Compare with database** (below).

## Diff-to-ALTER (Compare with database)

`read_live` reads the tables of the model in every schema it uses, however many tables the database has, and `diff_live` compares (bridge: `diff_model_with_connection`; the dialects must match). The result is a `MigrationPlan`:
- `steps`: one statement each, with a summary and a `destructive` flag. The flag is set for dropped tables and columns, and for type changes to another family or a smaller length or precision.
- `manual`: differences that are not turned into SQL, each with its reason.

A table that could not be read is neither created nor dropped; the plan says why.

Matching and comparison:
- Tables match by schema and name, columns by name, both ignoring case. A rename therefore shows as a drop plus an add, and the summary says so.
- Types are compared after folding aliases (`int4`/`integer`, `character varying`/`varchar`, …) and ignoring integer display widths.
- Defaults are compared without casts, quotes or outer parentheses, and numerically where both sides are numbers. Sequence and auto-increment defaults count as no default.

Step order:
1. drop foreign keys;
2. add, drop and alter columns;
3. create tables;
4. add foreign keys;
5. drop tables, only when asked ("Also drop tables that are not in the model").

Per dialect:
- PostgreSQL and DuckDB use `ALTER COLUMN … TYPE / SET|DROP DEFAULT / SET|DROP NOT NULL`. PostgreSQL adds `USING col::type`.
- MySQL and MariaDB restate the whole column with `MODIFY COLUMN`. The statement repeats what the live column has: default, collation, `AUTO_INCREMENT`, `ON UPDATE` and comment. If the column has something the model cannot hold, such as `INVISIBLE`, the change is `manual` (HDS-156).
- SQLite changes are left in `manual`, since it can only add and drop plain columns without rebuilding the table. Adding foreign keys to existing SQLite and DuckDB tables is left in `manual` too.
- DuckDB refuses `ALTER TABLE` on a table that other tables' foreign keys refer to, so those changes go to `manual`.

Always in `manual`:
- primary keys, unique keys, indexes and checks that differ;
- `NOT NULL` columns added without a default;
- key columns and calculated columns added to existing tables;
- a column that a calculated column still reads;
- a foreign key whose parent key is not in the database yet;
- on MySQL and MariaDB, a column that a foreign key of a table outside the model refers to;
- whatever the import could not take over.

On PostgreSQL the plan does not know views, or foreign keys of tables outside the model. The server can still refuse such a step after earlier ones ran.

A type change may lose data (and is marked so) when the family changes, or within a family when the new type is smaller: fewer integer bytes or a change of sign (`bigint` → `integer`), `double` → `real`, `timestamp` → `date` or `timestamptz` → `timestamp`, fewer digits before or after the decimal point, or a shorter length (MySQL's `VARCHAR` without a length is 255, its `DECIMAL` is `DECIMAL(10,0)`; DuckDB's is `DECIMAL(18,3)`). Only `date` → `timestamp`, `date`/`timestamp` → `timestamptz` (not on MySQL, whose `TIMESTAMP` holds 1970–2038 only) and larger sizes count as safe.

The UI shows the plan, marks steps that may lose data, and offers to copy the script. It runs the steps on the chosen non-read-only connection only after a confirmation that counts the risky statements and recommends a backup. A failure stops the script, and the statements already run stay applied.

## Reverse engineering

**Import from database** lists the schemas and tables to choose from. Up to 5,000 tables can be read at once; more are refused, not cut. The import can be canceled, and its report names the tables that were left out and why.

- Types, numbering, calculated columns, unique keys, indexes, checks, comments and collations are taken as the database gives them. What the model cannot hold is in the table's notes and in the report.
- A foreign key finds its table by schema and name, with its `ON DELETE` and `ON UPDATE`. One that leads outside the import is listed.
- SQLite gives no expression for a calculated column, so it becomes a plain one, with a note. It does not report checks.
- The result is laid out automatically: parents left of children, snapped to a 16 px grid.

**Refresh from database** reads the tables of a model again. Columns, keys and declared foreign keys are those of the database. Positions, roles, descriptions, relationships drawn by hand and tables the database does not have are kept. Columns that exist only in the model are removed. Everything that would go is named before anything changes.

## Conversion, export and suggestions

- **Conversion** to another database lists the type changes and what each one loses before it is applied.
- **Export as text:** SQL, DBML, Mermaid, or a data dictionary as Markdown or CSV. DBML and Mermaid were not checked with the parsers of those tools.
- **Suggested relationships** come from names, keys and types. Each shows its reasons and one of three levels, never a percentage. None is chosen beforehand. **Check against the data** looks up a sample of the values in the parent table. It only reads, and ends after the connection's time limit, or 30 seconds without one.

## Canvas

- Pan and zoom (20–250%), fit to screen, and a minimap that you click or drag to move the view. These come from `DiagramCanvas` in `design_system`, which the pipeline editor also uses (ADR-0052).
- Only the tables in view are built. A list beside the canvas holds all of them, also for screen readers, and **Show related tables** shows those within some steps of the selected one.
- Find highlights matching tables or columns; Enter goes to the next match.
- Two fingers on a trackpad pan the view, also above a table.
- Tables are dragged and snapped to a 16 px grid; dragging moves the whole selection. Within 6 px of lining up with another table (left, centre or right; top, centre or bottom), the selection is pulled into line and a dashed accent guide shows the alignment. An aligned axis keeps its alignment on drop; the other axis snaps to the grid (`alignment.dart`).
- Shift-click adds to the selection. Shortcuts: Ctrl/Cmd+A, Delete/Backspace, Esc, Ctrl/Cmd+Z, Ctrl+Shift+Z or Ctrl+Y, Ctrl/Cmd+S (save now).
- Double-click the canvas to add a table. Click a line to select its relationship.
- Relationship lines are horizontal and vertical segments that leave and enter cards on the side of the key column. `relationshipRoute` tries both sides of each card, with one vertical channel (a Z) or one horizontal channel (a detour) placed in the gap or beside nearby cards. It keeps the shortest route that passes no card (12 px clearance), and adds a cost per bend. Lines may cross each other. Only cards near the two ends are considered. In a debug build, 500 relationships among 500 tables route in about 90 ms.
- **Add table** puts the new card in the nearest free space (`freeSpot`). Double-click adds it where you click.
- Crow's-foot notation: two bars mark the "one" end and a crow's foot the "many" end. Unresolved many-to-many lines are drawn in the warning colour.
- Card sizes match `hds_modeler::layout` (`CardMetrics` in Dart), so engine layout and canvas agree.

## Tests

- `cargo test -p hds-modeler`: unit tests per module, plus integration tests:
  - `tests/round_trip.rs` reverse-engineers a SQLite schema, edits it, generates DDL, applies it to a new database, reverse-engineers that again and compares;
  - `tests/types.rs` reads native types, writes them again and compares, on each database;
  - `tests/scale.rs` compares 700 tables and lays out 5,000;
  - `tests/migrate.rs` creates a schema with rows, reverse-engineers it, edits the model, applies the migration plan, reverse-engineers again and checks that a second diff finds nothing left and the rows survived. It runs on SQLite and DuckDB, and on PostgreSQL and MySQL/MariaDB when `HDS_TEST_PG` / `HDS_TEST_MYSQL` are set.
- `apps/desktop/integration_test/modeler_ui_test.dart`: import, data check, refresh, conversion and export through the page, with the real engine and SQLite.
- `apps/desktop/test/model_{history,import,scale}_test.dart`: undo, import and large models.
- `apps/desktop/test/modeler_test.dart`: document round trip, routing and hit-testing, and the controller and UI flows against `FakeEngine`.
- `integration_test/engine_e2e_test.dart` ("Data Modeler…"): the same flows through the real engine and SQLite.
