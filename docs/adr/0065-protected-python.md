# ADR-0065: The bundled Python is not changed

- **Status:** Accepted
- **Date:** 2026-12-25
- **Extends:** [ADR-0051](0051-bundled-python-linux.md)

## Context

Every notebook uses the bundled Python or an environment made from it. A link in the environments folder, or a folder without `pyvenv.cfg`, could send a package operation into it. Packages from `pip install --user` came before the bundled ones without being listed anywhere.

## Decision

- **Only environments are changed.** Before each package operation `hds-kernel` checks that the target is an environment inside the app's folder and does not lead, also through links, into a protected runtime. Otherwise it refuses.
- **The runtime is sealed at packaging.** The last step of `bundle_python.sh` compiles all byte code with `compileall -f` by content, not by file time, then runs `python_manifest.py`. That writes the `EXTERNALLY-MANAGED` marker (PEP 668), so pip refuses in a terminal too, and `hds-manifest.json` with size and SHA-256 of each file, and takes away the write permission of the files. Nothing below `python/` may change afterwards.
- **Checks.** Before the first kernel, and before scheduled runs, a quick check compares names, sizes and link targets, and reads the contents of the interpreter, its library, the kernel launcher and the files Python runs at every start. A damaged runtime is refused with the name of a file. A full check reads everything.
- **Kernels use only their own packages.** `PYTHONNOUSERSITE` is set for kernels and what they start.
- **The release is checked.** `scripts/ci/smoke-bundle.sh` compares the packaged runtime with its list, tries a `pip install`, expects pip's refusal, and compares again.

- **Locks (added 2026-12-26).** A kernel holds a shared lock on its environment, or on the private copy of Python it runs on, and a change holds the only one ([ADR-0067](0067-finding-python-and-project-environments.md)).

## Consequences

- This finds damage and accidents. It is no protection against someone who can write to the installation: they could change the list and the app too.
- Code in a cell runs with the person's rights and can undo the environment variables. File permissions are the barrier, and in a `.deb` the files belong to root.
- A change of the same size in an ordinary library file is found only by the full check.
- To use a package installed with `--user`, add it to an environment.
- Runtimes packaged before this change have no list and are not checked.
