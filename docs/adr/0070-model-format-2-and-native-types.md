# ADR-0070: Model format 2 and native types

- **Status:** Accepted
- **Date:** 2026-12-26
- **Changes:** [ADR-0014](0014-data-modeler.md) (document format, undo, unknown fields)

## Context

An import lost what the model had no field for: exact types, automatic numbers, how calculated columns are kept, indexes, checks, and the schema of a foreign key's target (HDS-156 to HDS-161). A comparison then proposed to take these away from the database. The canvas built every table, and an import stopped at 500.

## Decision

- **A type belongs to a database, or is portable.** A native type is written unchanged for its own database. For another one it is translated and a warning says what is lost. If there is nothing like it, no DDL is made until another type is chosen.
- **A model is saved in the lowest format that holds it.** Format 1 stays as earlier versions wrote it. The first save in format 2 first puts a copy of the file into `models/.history/<id>/`. An older app refuses a format 2 file and does not change it.
- **Nothing unknown is dropped.** The app keeps fields it does not know, at every level, and writes them back.
- **A file that cannot be read is not lost.** Saving over one, for example with the marks of a Git conflict, keeps it beside the new one as `<id>.unreadable-<time>.json`.
- **A comparison never creates or drops a table it could not read.** What it cannot do safely is listed for the person to do by hand. On MySQL and MariaDB a changed column is written with everything the live column has.
- **Suggested relationships** show their reasons and one of three levels, never a percentage. None is chosen beforehand. The check against the data reads a sample and writes nothing.
- **Undo keeps differences, and the canvas builds only the tables in view.** A list holds all of them.
- **A database counts as tested only when tests ran on a real server.**

## Consequences

- Models of earlier versions can show type differences that were hidden before. Nothing runs without confirmation.
- One type that cannot be used, such as an enum value with `;`, stops DDL and comparison of the whole model.
- An import takes up to 5,000 tables, and a model file up to 128 MiB. More is refused, not cut.
- A refresh takes the columns of the database. Columns that exist only in the model are removed; they are named first.
- On PostgreSQL a plan knows neither views nor foreign keys of tables outside the model. The server can still refuse such a step after earlier ones ran.
- DBML and Mermaid output was not checked with the parsers of those tools.
