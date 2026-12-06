# Task Roulette

Flutter task manager with Android and web support, plus Linux and Windows desktop targets.

## Build, run, and verify

- `flutter pub get`
- Windows desktop: `./dev.ps1` or `flutter run -d windows`
- Web: `./dev.ps1 chrome` or `flutter run -d chrome`
- Linux desktop: `./dev.sh` or `flutter run -d linux`
- `flutter analyze`
- `flutter test`

Windows desktop development requires Flutter's Windows desktop support and Visual Studio with the **Desktop development with C++** workload. Generate the native runner once with `flutter create --platforms=windows .` if `windows/` is absent. Android development additionally requires Android Studio/SDK and a JDK.

`dev.ps1` reads Firebase values from `android/app/google-services.json` and optional OAuth values from the ignored `.env` file, then passes them as Dart defines. `dev.sh` provides the equivalent Linux workflow.

## Architecture and change guidance

- `AppShell` in `lib/main.dart` hosts Starred, Today, and All Tasks. Providers manage task, auth, and theme state; `TaskProvider` also manages drill-down navigation in All Tasks.
- SQLite schema and sequential migrations live in `lib/data/database_helper.dart`. Core tables include tasks, task relationships, dependencies, today's pinned tasks, schedules, and the sync queue. Never edit a migration already released; add a new migration and keep backup validation and tests in sync.
- Cloud sync uses `SyncService` and Firestore REST calls. When adding a task field, update the Task model, `taskToFirestoreFields`, and `taskFromFirestoreDoc`.
- Provider mutations must call `_refreshAfterMutation()` so lists, auxiliary data, listeners, and sync callbacks stay current. Refresh `_currentParent` when mutating the task currently shown as the parent.
- Reuse shared dialogs and flows; consult `docs/UI_VIEWS.md` and existing widgets before creating another picker or multi-step flow.
- Dynamic text inside a `Row` must be constrained with `Expanded` or `Flexible`.
- Today's 5 suggestion selection must pass schedule boosts, deadline data, and normalization inputs to `pickWeightedN()`; keep `docs/TODAYS_FIVE_ALGORITHM.md` current when changing the algorithm.
- Use `showInfoSnackBar()` from `lib/utils/display_utils.dart` for app snackbars and reuse its shared icon constants.
- Keep layouts usable on narrow phones and wide desktop windows.
- Verify documentation claims against the current code.

## Product and development preferences

- Favor low cognitive load and sensible defaults. Use natural language in the UI instead of implementation terms.
- For bug fixes, capture the reproduced behavior in a test when practical and document non-obvious fixes in code.
- For UI changes, check both phone and desktop widths and update `docs/UI_VIEWS.md` to match the actual interaction.
- Tests use `sqflite_common_ffi` and in-memory SQLite. Use existing helpers in `test/helpers/` for asynchronous widget setup.
- Keep build, signing, and platform notes accurate for the platforms the app actually supports.

## Git and secrets

- Do not commit unless the user explicitly asks.
- Keep `.env`, signing keys, and local credentials out of version control.
- Before changing releases, signing, database migrations, or destructive data flows, inspect the relevant existing workflow and safeguards.
