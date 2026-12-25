#!/usr/bin/env node
// Checks that a built app carries the native libraries it opens, under the
// names it opens them by.
//
//   node tools/check_native_libraries.mjs <Runner.app | app.apk>...
//
// Compiling a library and bundling it are two steps, and an app without one
// still builds, installs and starts. It is the first sealed message, or the
// first try at Tor, that fails, on somebody's phone.
//
// The names are the ones flutter_rust_bridge's loader uses: on iOS
// `<stem>.framework/<stem>`, on Android `lib<stem>.so` for each processor.
import { execFileSync } from 'node:child_process';
import { existsSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

export const STEMS = ['libsignal_frb', 'rust_lib_tor'];

/** Every file of [app] that has to be there, and is not. */
export function missing(app, entries) {
  if (app.endsWith('.app')) {
    return STEMS.map((stem) => join(app, 'Frameworks', `${stem}.framework`, stem)).filter(
      (file) => !existsSync(file),
    );
  }
  const names = new Set(entries ?? execFileSync('unzip', ['-Z1', app], { encoding: 'utf8' }).split('\n'));
  // The processors the app was built for, read off Flutter's own library: a
  // package for one of them has to have everything for that one.
  const abis = [...names].map((n) => /^lib\/([^/]+)\/libflutter\.so$/.exec(n)?.[1]).filter(Boolean);
  if (abis.length === 0) return ['lib/<processor>/libflutter.so'];
  return abis.flatMap((abi) => STEMS.map((stem) => `lib/${abi}/lib${stem}.so`)).filter((n) => !names.has(n));
}

function main(apps) {
  if (apps.length === 0) throw new Error('usage: check_native_libraries.mjs <Runner.app | app.apk>...');
  for (const app of apps) {
    const gone = missing(app);
    if (gone.length > 0) throw new Error(`${app} does not carry:\n  ${gone.join('\n  ')}`);
    if (app.endsWith('.app')) {
      for (const stem of STEMS) {
        const { size } = statSync(join(app, 'Frameworks', `${stem}.framework`, stem));
        console.log(`${stem}: ${(size / 1024 / 1024).toFixed(1)} MB`);
      }
    }
    console.log(`${app}: carries ${STEMS.join(' and ')}`);
  }
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  try {
    main(process.argv.slice(2));
  } catch (error) {
    console.error(error.message);
    process.exit(1);
  }
}
