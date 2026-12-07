#!/usr/bin/env bun
// Builds the bundled app tree for the Windows MSI (port/tools/package-windows.ps1).
import { cpSync, existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { buildProduct, copyAppFiles } from './app-files.ts';
import { vscodeSrc } from './vscode-src.ts';

if (process.platform !== 'win32') {
	throw new Error('package-windows runs on Windows');
}

const arch = process.env.WINDOWS_ARCH;
if (arch !== 'x64' && arch !== 'arm64') {
	throw new Error(`WINDOWS_ARCH must be x64 or arm64, got ${arch ?? '(unset)'}`);
}
const runnerArch = process.arch === 'arm64' ? 'arm64' : process.arch === 'x64' ? 'x64' : undefined;
if (!runnerArch || runnerArch !== arch) {
	throw new Error(`runner architecture ${process.arch} does not match requested package ${arch}`);
}

const root = join(import.meta.dir, '../..');
const targetDir = process.env.CARGO_TARGET_DIR ?? join(root, 'native/target');
const extensionsDir = process.env.VSCODE_GPUI_EXTENSIONS ?? join(vscodeSrc, 'extensions');
const out = process.env.OUT;
if (!out) {
	throw new Error('OUT must name the clean Windows staging directory');
}
const exe = join(targetDir, 'release/vsrustium.exe');
const bun = Bun.which('bun');
if (!existsSync(exe)) {
	throw new Error(`release executable not found: ${exe}`);
}
if (!bun) {
	throw new Error('bun executable is not on PATH');
}
if (!existsSync(extensionsDir)) {
	throw new Error(`built-in extensions directory not found: ${extensionsDir}`);
}

rmSync(out, { recursive: true, force: true });
const app = join(out, 'resources/app');
mkdirSync(app, { recursive: true });
cpSync(exe, join(out, 'vsrustium.exe'));
cpSync(realpathSync(bun), join(out, 'bun.exe'));

const product = await buildProduct();
writeFileSync(join(app, 'product.json'), JSON.stringify(product, null, '\t'));
await copyAppFiles(app, extensionsDir, 'win32', arch);

for (const required of [
	join(out, 'vsrustium.exe'),
	join(out, 'bun.exe'),
	join(app, 'product.json'),
	join(app, 'out-exthost/bootstrap-exthost.js'),
	join(app, 'ThirdPartyNotices.txt'),
]) {
	if (!existsSync(required)) {
		throw new Error(`required staged application file is missing: ${required}`);
	}
}

const appPackage = JSON.parse(readFileSync(join(app, 'product.json'), 'utf8'));
console.log(`staged ${appPackage.version}.${appPackage.release} (${arch}) at ${out}`);
