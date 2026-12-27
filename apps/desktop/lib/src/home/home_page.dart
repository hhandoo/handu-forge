import 'dart:async';
import 'dart:math' as math;

import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

import '../app/app_controller.dart';
import '../app/scope.dart';
import '../connections/connections_controller.dart';
import '../connections/connections_page.dart';
import '../engine/engine.dart';
import '../modeler/modeler_dialogs.dart';
import '../prep/prep_page.dart';
import '../settings/move_report.dart';
import '../shell/actions.dart';

/// Start page. Without a project: a welcome with the main actions and recent
/// projects. With a project: an overview of what it holds (datasets, saved
/// queries, models, recipes, connections), quick actions and recent work.
/// Every figure comes from the engine; nothing is a placeholder.
class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[scope.app, scope.modeler, scope.prep, scope.connections]),
      builder: (BuildContext context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final scope = AppScope.of(context);
    final app = scope.app;
    final c = context.hds;
    // Not again after a failure: that notifies too, and would ask once a frame.
    // The Connections page tries again.
    bool needed(ConnectionsController conns) => !conns.loaded && !conns.loading && conns.loadError == null;
    if (needed(scope.connections)) {
      // Loading notifies listeners, which must not happen during a build.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final conns = scope.connections;
        if (needed(conns)) {
          unawaited(conns.load());
        }
      });
    }
    final project = app.project;
    return Material(
      color: c.canvas,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (project != null) _ProjectHeader(project: project),
          Expanded(
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints box) {
                final wide = box.maxWidth >= 1100;
                return ListView(
                  children: <Widget>[
                    // It scrolls away: with large text it can fill a small window.
                    if (project == null) const _WelcomeHeader(),
                    Container(
                      alignment: Alignment.topCenter,
                      padding: const EdgeInsets.all(HdsSpace.xxl),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 1320),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            const _MovedCard(),
                            if (project != null) ...<Widget>[const _ProjectStats(), const SizedBox(height: HdsSpace.xxl)],
                            const _SectionTitle(title: 'Start', subtitle: 'Common tasks. Everything stays on this computer.'),
                            const SizedBox(height: HdsSpace.md),
                            _QuickActions(hasProject: project != null),
                            const SizedBox(height: HdsSpace.xxl),
                            if (wide)
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Expanded(flex: 3, child: _mainColumn(project)),
                                  const SizedBox(width: HdsSpace.xl),
                                  const Expanded(flex: 2, child: _EnvironmentCard()),
                                ],
                              )
                            else ...<Widget>[_mainColumn(project), const SizedBox(height: HdsSpace.xl), const _EnvironmentCard()],
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _mainColumn(ProjectSummary? project) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      if (project != null) ...<Widget>[
        // Another project starts anew: it never shows the one before.
        _ProjectContents(key: ValueKey<String>(project.path)), const SizedBox(height: HdsSpace.xl),
      ],
      const _RecentProjects(),
    ],
  );
}

/// Says once where the data of an earlier version is now, until it is
/// dismissed.
class _MovedCard extends StatefulWidget {
  const _MovedCard();

  @override
  State<_MovedCard> createState() => _MovedCardState();
}

class _MovedCardState extends State<_MovedCard> {
  /// Being noted; the engine may first have to finish the move.
  bool _dismissed = false;

  Future<void> _dismiss(AppController app) async {
    setState(() => _dismissed = true);
    final ok = await app.acknowledgeRelocation();
    if (!ok && mounted) {
      setState(() => _dismissed = false);
    }
  }

  // A const widget is not rebuilt with its parent, so it listens itself.
  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context).app;
    return ListenableBuilder(
      listenable: app,
      builder: (BuildContext context, _) {
        final r = app.storage?.relocation;
        if (r == null || r.seen || _dismissed) {
          return const SizedBox.shrink();
        }
        return Padding(
          key: const ValueKey<String>('home-moved'),
          padding: const EdgeInsets.only(bottom: HdsSpace.xxl),
          child: SectionCard(
            framed: true,
            title: 'Your data was moved',
            icon: Icons.drive_file_move_outline,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                SelectableText('Your data is now in ${r.to}. The original is still in ${r.from}.'),
                const SizedBox(height: HdsSpace.lg),
                MoveReport(receipt: r, brief: true),
                const SizedBox(height: HdsSpace.lg),
                Wrap(
                  spacing: HdsSpace.md,
                  runSpacing: HdsSpace.md,
                  children: <Widget>[
                    OutlinedButton(
                      key: const ValueKey<String>('home-moved-details'),
                      onPressed: () => app.openSettings('storage'),
                      child: const Text('Details'),
                    ),
                    OutlinedButton(
                      key: const ValueKey<String>('home-moved-dismiss'),
                      onPressed: () => unawaited(_dismiss(app)),
                      child: const Text('Dismiss'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.title, this.subtitle});

  final String title;
  final String? subtitle;

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.end,
    children: <Widget>[
      Semantics(header: true, child: Text(title, style: context.text.titleSmall)),
      if (subtitle != null) ...<Widget>[
        const SizedBox(width: HdsSpace.md),
        Flexible(
          child: Text(
            subtitle!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: context.text.bodySmall?.copyWith(color: context.hds.textMuted),
          ),
        ),
      ],
    ],
  );
}

/// Header when no project is open.
class _WelcomeHeader extends StatelessWidget {
  const _WelcomeHeader();

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final info = scope.engine.appInfo();
    final a = AppActions(context);
    final c = context.hds;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xxl, vertical: HdsSpace.xl),
      decoration: BoxDecoration(
        color: c.panel,
        border: Border(bottom: BorderSide(color: c.border)),
      ),
      // Narrow workspaces put the buttons under the text; beside it the text
      // would be squeezed into a tall column.
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints box) {
          final text = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('Welcome to ${info.name}', style: context.text.titleLarge),
              const SizedBox(height: HdsSpace.xs),
              Text(
                'A local-first workbench for files and databases: explore data, write SQL, prepare datasets and design models. '
                'Projects keep your datasets, queries, models and recipes together in one folder.',
                style: context.text.bodyMedium?.copyWith(color: c.textMuted),
              ),
            ],
          );
          final buttons = Wrap(
            spacing: HdsSpace.md,
            runSpacing: HdsSpace.md,
            children: <Widget>[
              FilledButton.icon(
                onPressed: a.newProject,
                icon: const Icon(Icons.create_new_folder_outlined),
                label: const Text('New project'),
              ),
              OutlinedButton.icon(
                onPressed: a.openProject,
                icon: const Icon(Icons.folder_open_outlined),
                label: const Text('Open project'),
              ),
            ],
          );
          if (box.maxWidth < 760) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                text,
                const SizedBox(height: HdsSpace.lg),
                buttons,
              ],
            );
          }
          return Row(
            children: <Widget>[
              Expanded(child: text),
              const SizedBox(width: HdsSpace.xxl),
              buttons,
            ],
          );
        },
      ),
    );
  }
}

class _ProjectHeader extends StatelessWidget {
  const _ProjectHeader({required this.project});

  final ProjectSummary project;

  Future<void> _rename(BuildContext context) async {
    final name = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => _RenameDialog(name: project.name),
    );
    if (name != null && name.trim().isNotEmpty && context.mounted) {
      await AppScope.of(context).app.renameProject(name);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final a = AppActions(context);
    return WorkspaceHeader(
      icon: Icons.folder_open_outlined,
      title: project.name,
      subtitle: project.path,
      actions: <Widget>[
        ToolbarButton(icon: Icons.drive_file_rename_outline, label: 'Rename', onPressed: () => _rename(context)),
        ToolbarButton(icon: Icons.fact_check_outlined, label: 'Check integrity', onPressed: a.checkIntegrity),
        ToolbarButton(icon: Icons.backup_outlined, label: 'Back up', onPressed: scope.app.backupProject),
        ToolbarButton(icon: Icons.save_as_outlined, label: 'Save as…', onPressed: a.saveProjectAs),
        ToolbarButton(icon: Icons.close, label: 'Close project', tooltip: 'Close project', onPressed: scope.app.closeProject),
      ],
    );
  }
}

/// Asks for the project's new name; returns null when nothing should change.
class _RenameDialog extends StatefulWidget {
  const _RenameDialog({required this.name});

  final String name;

  @override
  State<_RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<_RenameDialog> {
  // Disposed with the dialog, not when it is closed: its field is still shown
  // while it fades out.
  late final TextEditingController _name = TextEditingController.fromValue(
    TextEditingValue(
      text: widget.name,
      selection: TextSelection(baseOffset: 0, extentOffset: widget.name.length),
    ),
  );

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    if (_name.text.trim().isNotEmpty) {
      Navigator.pop(context, _name.text);
    }
  }

  @override
  Widget build(BuildContext context) => HdsDialog(
    title: 'Rename project',
    width: HdsSize.dialogSm,
    content: HdsField(
      label: 'Project name',
      child: TextField(key: const ValueKey<String>('rename-project'), controller: _name, autofocus: true, onSubmitted: (_) => _submit()),
    ),
    actions: <Widget>[
      OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      ListenableBuilder(
        listenable: _name,
        builder: (BuildContext context, _) =>
            FilledButton(onPressed: _name.text.trim().isEmpty ? null : _submit, child: const Text('Rename')),
      ),
    ],
  );
}

/// Counts of what the project holds; each opens its workspace.
class _ProjectStats extends StatelessWidget {
  const _ProjectStats();

  // A const widget is not rebuilt with its parent, so it listens itself.
  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[scope.app, scope.modeler, scope.prep, scope.connections, scope.sqlStudio]),
      builder: (BuildContext context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final scope = AppScope.of(context);
    final app = scope.app;
    String count(int n, bool loaded) => loaded ? '$n' : '…';
    final conns = scope.connections;
    final tiles = <Widget>[
      StatTile(
        label: 'Data models',
        value: count(scope.modeler.models.length, scope.modeler.listLoaded),
        icon: Icons.schema_outlined,
        caption: 'Data modeler',
        onTap: () => app.setWorkspace(Workspace.modeler),
      ),
      StatTile(
        label: 'Preparation recipes',
        value: count(scope.prep.recipes.length, scope.prep.listLoaded),
        icon: Icons.auto_fix_high_outlined,
        caption: 'Data preparation',
        onTap: () => app.setWorkspace(Workspace.prep),
      ),
      StatTile(
        label: 'Saved connections',
        value: conns.loadError != null && !conns.loaded ? '—' : count(conns.connections.length, conns.loaded),
        icon: Icons.storage_outlined,
        caption: conns.loadError != null && !conns.loaded
            ? 'Could not be read'
            : conns.sessions.isEmpty
            ? 'None open'
            : '${conns.sessions.length} open now',
        onTap: () => app.setWorkspace(Workspace.connections),
      ),
      StatTile(
        label: 'SQL Studio tabs',
        value: '${scope.sqlStudio.tabs.length}',
        icon: Icons.code,
        caption: 'Open in this session',
        onTap: () => app.setWorkspace(Workspace.sqlStudio),
      ),
    ];
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints box) {
        final perRow = box.maxWidth >= 1000 ? 4 : 2;
        final width = (box.maxWidth - HdsSpace.lg * (perRow - 1)) / perRow;
        return Wrap(
          spacing: HdsSpace.lg,
          runSpacing: HdsSpace.lg,
          children: <Widget>[for (final t in tiles) SizedBox(width: width, child: t)],
        );
      },
    );
  }
}

class _QuickAction {
  const _QuickAction(this.icon, this.title, this.description, this.onTap, {this.disabledReason});

  final IconData icon;
  final String title;
  final String description;
  final VoidCallback? onTap;
  final String? disabledReason;
}

class _QuickActions extends StatelessWidget {
  const _QuickActions({required this.hasProject});

  final bool hasProject;

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final app = scope.app;
    final a = AppActions(context);
    const needsProject = 'Open or create a project first';
    final actions = <_QuickAction>[
      _QuickAction(Icons.file_open_outlined, 'Open data file', 'CSV, Parquet, JSON, Excel, SQLite or DuckDB files', a.openDataFile),
      _QuickAction(Icons.code, 'New SQL query', 'Query local files or a connected database in SQL Studio', () {
        app.setWorkspace(Workspace.sqlStudio);
        scope.sqlStudio.newTab();
      }),
      _QuickAction(Icons.terminal, 'New SQL console', 'A DuckDB console next to your files in the data explorer', a.newSqlConsole),
      _QuickAction(Icons.add_link, 'New connection', 'Connect to a database server or a database file', () {
        app.setWorkspace(Workspace.connections);
        unawaited(newConnection(context, scope.connections));
      }),
      _QuickAction(
        Icons.auto_fix_high_outlined,
        'New recipe',
        'Clean, reshape and combine a file step by step',
        hasProject
            ? () {
                app.setWorkspace(Workspace.prep);
                unawaited(newRecipeFlow(context, scope.prep));
              }
            : null,
        disabledReason: needsProject,
      ),
      _QuickAction(
        Icons.schema_outlined,
        'New data model',
        'Design tables and relationships, then generate DDL',
        hasProject
            ? () async {
                final r = await askNewModel(context);
                if (r != null) {
                  app.setWorkspace(Workspace.modeler);
                  await scope.modeler.create(r.$1, r.$2);
                }
              }
            : null,
        disabledReason: needsProject,
      ),
    ];
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints box) {
        final perRow = box.maxWidth >= 1200
            ? 6
            : box.maxWidth >= 800
            ? 3
            : 2;
        final width = (box.maxWidth - HdsSpace.lg * (perRow - 1)) / perRow;
        // A line of title and two of description; they grow with the text.
        const lines = 52.0;
        final height = 118 - lines + math.max(lines, MediaQuery.textScalerOf(context).scale(lines));
        return Wrap(
          spacing: HdsSpace.lg,
          runSpacing: HdsSpace.lg,
          children: <Widget>[
            for (final q in actions)
              SizedBox(
                width: width,
                height: height,
                child: _ActionCard(action: q),
              ),
          ],
        );
      },
    );
  }
}

class _ActionCard extends StatelessWidget {
  const _ActionCard({required this.action});

  final _QuickAction action;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    final enabled = action.onTap != null;
    final quiet = context.text.bodySmall?.copyWith(color: c.textMuted);
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(HdsRadius.md),
        border: Border.all(color: c.border),
      ),
      child: HdsPressable(
        onPressed: action.onTap,
        fill: c.panel,
        hoverColor: c.hover,
        padding: const EdgeInsets.all(HdsSpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            IconTile(icon: action.icon),
            const SizedBox(height: HdsSpace.md),
            // A disabled card is quiet, not faint: it says what is missing.
            Text(
              action.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: enabled ? context.text.titleSmall : context.text.titleSmall?.copyWith(color: c.textMuted),
            ),
            const SizedBox(height: HdsSpace.xxs),
            Expanded(
              child: Text(
                enabled ? action.description : (action.disabledReason ?? action.description),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: quiet,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The open project's datasets and saved queries.
class _ProjectContents extends StatefulWidget {
  const _ProjectContents({super.key});

  @override
  State<_ProjectContents> createState() => _ProjectContentsState();
}

class _ProjectContentsState extends State<_ProjectContents> {
  late Future<(List<DatasetRefDto>, List<SavedQueryDto>)> _contents;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reload();
  }

  void _reload() {
    final engine = AppScope.of(context).engine;
    _contents = Future.wait(<Future<Object>>[engine.projectDatasets(), engine.savedQueries()])
        .then((List<Object> r) => (r[0] as List<DatasetRefDto>, r[1] as List<SavedQueryDto>));
  }

  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    final c = context.hds;
    return FutureBuilder<(List<DatasetRefDto>, List<SavedQueryDto>)>(
      future: _contents,
      builder: (BuildContext context, AsyncSnapshot<(List<DatasetRefDto>, List<SavedQueryDto>)> snap) {
        final refresh = ToolbarIconButton(icon: Icons.refresh, tooltip: 'Refresh', onPressed: () => setState(_reload));
        if (snap.hasError) {
          return SectionCard(
            framed: true,
            title: 'Project contents',
            trailing: <Widget>[refresh],
            child: Text(describeError(snap.error!), style: TextStyle(color: c.danger)),
          );
        }
        final data = snap.data;
        final datasets = data?.$1 ?? const <DatasetRefDto>[];
        final queries = data?.$2 ?? const <SavedQueryDto>[];
        // No number until it is known.
        String counted(String title, int n) => data == null ? title : '$title ($n)';
        Widget body(List<Widget> rows, String empty) {
          if (data == null) {
            return const Padding(padding: EdgeInsets.all(HdsSpace.xl), child: HdsActivityBar());
          }
          if (rows.isEmpty) {
            return Padding(
              padding: const EdgeInsets.all(HdsSpace.xl),
              child: Text(empty, style: context.text.bodySmall?.copyWith(color: c.textMuted)),
            );
          }
          return _rows(rows);
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SectionCard(
              framed: true,
              title: counted('Datasets', datasets.length),
              description: 'Files opened while this project is open',
              icon: Icons.table_chart_outlined,
              trailing: <Widget>[refresh],
              padding: EdgeInsets.zero,
              child: body(<Widget>[
                for (final d in datasets.take(10))
                  _ListRow(
                    icon: Icons.table_chart_outlined,
                    title: d.name,
                    subtitle: d.sourcePath,
                    trailing: StatusBadge(label: d.format.toUpperCase()),
                    onTap: () {
                      scope.app.setWorkspace(Workspace.explorer);
                      unawaited(scope.explorer.openFile(d.sourcePath));
                    },
                  ),
              ], 'Files you open while this project is open are listed here.'),
            ),
            const SizedBox(height: HdsSpace.xl),
            SectionCard(
              framed: true,
              title: counted('Saved queries', queries.length),
              description: 'Queries kept with the project',
              icon: Icons.bookmark_border,
              padding: EdgeInsets.zero,
              child: body(<Widget>[
                for (final q in queries.take(10))
                  _ListRow(
                    icon: Icons.description_outlined,
                    title: q.name,
                    subtitle: q.sql.replaceAll('\n', ' '),
                    trailing: Text(describeTime(q.updatedAt), style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                    onTap: () {
                      scope.app.setWorkspace(Workspace.explorer);
                      scope.explorer.openSqlConsole(initialSql: q.sql);
                    },
                  ),
              ], 'Save queries from SQL Studio or a SQL console to keep them with the project.'),
            ),
          ],
        );
      },
    );
  }
}

class _ListRow extends StatelessWidget {
  const _ListRow({required this.icon, required this.title, required this.subtitle, this.trailing, this.onTap, this.enabled = true});

  final IconData icon;
  final String title;
  final String subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final c = context.hds;
    return HdsPressable(
      onPressed: enabled ? onTap : null,
      hoverColor: c.hover,
      radius: 0,
      padding: const EdgeInsets.symmetric(horizontal: HdsSpace.xl, vertical: HdsSpace.md),
      child: Row(
        children: <Widget>[
          Icon(icon, size: HdsSize.iconMd, color: c.textMuted),
          const SizedBox(width: HdsSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodyMedium?.copyWith(fontWeight: FontWeight.w500, color: enabled ? null : c.textMuted),
                ),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.text.bodySmall?.copyWith(color: c.textMuted),
                ),
              ],
            ),
          ),
          if (trailing != null) ...<Widget>[const SizedBox(width: HdsSpace.md), trailing!],
        ],
      ),
    );
  }
}

/// Rows with a hairline between them.
Widget _rows(List<Widget> rows) => Column(
  crossAxisAlignment: CrossAxisAlignment.stretch,
  children: <Widget>[
    for (final (int i, Widget row) in rows.indexed) ...<Widget>[if (i > 0) const Divider(height: 1), row],
  ],
);

class _RecentProjects extends StatelessWidget {
  const _RecentProjects();

  // A const widget is not rebuilt with its parent, so it listens itself.
  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(listenable: scope.app, builder: (BuildContext context, _) => _build(context));
  }

  Widget _build(BuildContext context) {
    final app = AppScope.of(context).app;
    final c = context.hds;
    final recent = app.recentProjects;
    return SectionCard(
      framed: true,
      title: 'Recent projects',
      description: 'Projects opened on this computer',
      icon: Icons.history,
      padding: EdgeInsets.zero,
      child: recent.isEmpty
          ? Padding(
              padding: const EdgeInsets.all(HdsSpace.xl),
              child: Text(
                'No recent projects. Create one to keep datasets, queries, models and recipes together.',
                style: context.text.bodySmall?.copyWith(color: c.textMuted),
              ),
            )
          : _rows(<Widget>[
              for (final r in recent)
                _ListRow(
                  icon: r.exists ? Icons.folder_outlined : Icons.folder_off_outlined,
                  title: r.name,
                  subtitle: r.exists ? r.path : '${r.path} (not found)',
                  enabled: r.exists,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (app.project?.path == r.path) ...<Widget>[
                        const StatusBadge(label: 'Open', tone: HdsTone.success, dot: true),
                        const SizedBox(width: HdsSpace.md),
                      ],
                      Text(describeTime(r.lastOpenedAt), style: context.text.bodySmall?.copyWith(color: c.textMuted)),
                      const SizedBox(width: HdsSpace.xs),
                      ToolbarIconButton(
                        icon: Icons.close,
                        tooltip: 'Remove from list (the project is not deleted)',
                        onPressed: () => app.forgetRecent(r.path),
                      ),
                    ],
                  ),
                  onTap: () => app.openProject(r.path),
                ),
            ]),
    );
  }
}

/// Facts about this installation: engine, network policy and credentials.
class _EnvironmentCard extends StatelessWidget {
  const _EnvironmentCard();

  // A const widget is not rebuilt with its parent, so it listens itself.
  @override
  Widget build(BuildContext context) {
    final scope = AppScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[scope.app, scope.connections]),
      builder: (BuildContext context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final scope = AppScope.of(context);
    final app = scope.app;
    final info = scope.engine.appInfo();
    final creds = scope.connections.credentials;
    final offline = app.network.offlineMode;
    return SectionCard(
      framed: true,
      title: 'Environment',
      description: 'This installation and its network policy',
      icon: Icons.verified_user_outlined,
      trailing: <Widget>[TextButton(onPressed: () => app.setWorkspace(Workspace.settings), child: const Text('Settings'))],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Wrap(
            spacing: HdsSpace.sm,
            runSpacing: HdsSpace.sm,
            children: <Widget>[
              StatusBadge(
                label: offline ? 'Offline mode' : 'Online for your connections',
                tone: offline ? HdsTone.warning : HdsTone.success,
                dot: true,
              ),
              const StatusBadge(label: 'No telemetry', icon: Icons.visibility_off_outlined),
              const StatusBadge(label: 'No accounts', icon: Icons.person_off_outlined),
            ],
          ),
          const SizedBox(height: HdsSpace.lg),
          KeyValueTable(
            labelWidth: 140,
            rows: <(String, String)>[
              ('Version', '${info.version} (${info.os}/${info.arch})'),
              ('Analytical engine', 'DuckDB ${info.duckdbVersion}'),
              ('Remote databases', app.network.blockDatabaseConnections ? 'Blocked' : 'Allowed'),
              ('Update checks', offline || !app.network.updateChecksEnabled ? 'Off' : 'GitHub Releases only'),
              (
                'Credential store',
                creds != null
                    ? _credentialText(creds)
                    : scope.connections.loadError != null
                    ? 'Could not be read'
                    : 'Checking…',
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _credentialText(CredentialStatusDto s) {
    if (s.osVaultAvailable) {
      return s.osVaultName.isEmpty ? 'Operating system vault' : s.osVaultName;
    }
    if (s.fileVaultExists) {
      return s.fileVaultUnlocked ? 'Encrypted file (unlocked)' : 'Encrypted file (locked)';
    }
    return 'No vault found; encrypted file not set up';
  }
}
