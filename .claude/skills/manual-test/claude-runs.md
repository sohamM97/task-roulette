# When Claude runs the manual tests

Claude builds a web copy of the app in a temp folder and drives it in headless Chrome with [driver.mjs](driver.mjs). Needs `google-chrome` and Node 22 or later.

## Set up the copy

1. Make a temp folder and copy the working tree into it, uncommitted changes included. Leave out `build`, `.git`, `.dart_tool`, `.claude`, `.env` and `android`. Without the Firebase values the copy cannot sign in or sync.
2. Every browser page starts with an empty database. For data the UI cannot create, such as past dates, add `lib/main_seeded.dart` **in the copy**. It sets `databaseFactory = databaseFactoryFfiWeb`, inserts rows through `DatabaseHelper`, then calls `main()` from `main.dart`. Read the rows from `Uri.base.queryParameters` so that one build serves every scenario.
3. In the copy, run `flutter pub get --offline`, then `flutter build web --release --no-web-resources-cdn --no-wasm-dry-run`, with `-t lib/main_seeded.dart` if it exists. The build takes about 40 seconds.

## Write and run the tests

Import `start` from `driver.mjs` in a script in the temp folder:

```js
const b = await start({root: '<copy>/build/web', out: '<temp>/shots'});
const p = await b.page('arrows', 411, 820, 'seed=2026-12-26:95'); // name, width, height, query
await p.load();
await p.tap(/^Stats/);
console.log(await p.text());   // labels on screen, as a screen reader gets them
await p.shot('stats');         // PNG in out/
console.log(p.errors);         // uncaught errors and console errors
await b.stop();
```

- Each page has its own storage, so independent scenarios can run at the same time.
- Print PASS or FAIL for each test, with the text on screen when it fails.
- Test at 411x820 and 1280x800, and in dark mode when the look changed. Open the screenshots and look at them; matching text does not prove that a layout is right.

## Mistakes that look like app bugs

Check a failure against a screenshot before reporting it.

- The character picker opens by itself on the first visit to Stats, after a delay. Wait for "Save", tap it, then go on.
- The Add Task dialog has its name field focused. Type with `p.type()` without tapping first, and type before toggling Inbox, because the toggle takes the focus away.
- A card of an Inbox task has a "file this task" button that `p.tap` can hit. Turn Inbox off when the test needs to open the task.
- "Today" is a tab, a chart label and part of "completed today". Match the longer text around it.
- The + button has no label. Tap it by position with `p.tapAt(x, y)`.
- Use `p.flick` for a quick swipe. `p.drag` is slow, so it turns a page only after passing its middle.

## Problems found

Report a bug in the change, and fix it only if the user asked for fixes or it belongs to work in progress in this session. Write a failing test first, then rebuild the copy and repeat the scenario.

## Report

1. **What was tried**, with the result of each test: passed, failed, or inconclusive.
2. **Failures**, with what happened and whether it is fixed.
3. **What the user should try**: only failures that need their eye and tests that were inconclusive or impossible here. Write each one out in full, following the checklist rules in [SKILL.md](SKILL.md).

These always go to the user when the change affects them: how a gesture or animation feels, Android and Linux behaviour, and sync. Say that the tests ran on the web build. Never report a test as passed if it did not run.

Delete the temp folder at the end.
