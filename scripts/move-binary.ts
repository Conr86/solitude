// Copyright 2019-2023 Tauri Programme within The Commons Conservancy
// SPDX-License-Identifier: Apache-2.0
// SPDX-License-Identifier: MIT

/**
 * This script is used to rename the binary with the platform specific postfix.
 * When `tauri build` is run, it looks for the binary name appended with the platform specific postfix.
 */
import { execa } from "execa";
import fs from "fs";

const extension = process.platform === "win32" ? ".exe" : "";

async function main() {
  const rustInfo = (await execa("rustc", ["-vV"])).stdout;
  const targetTriple = /host: (\S+)/g.exec(rustInfo)?.[1];
  if (!targetTriple) {
    console.error("Failed to determine platform target triple");
  }
  fs.renameSync(
    `src-tauri/binaries/server${extension}`,
    `src-tauri/binaries/server-${targetTriple}${extension}`,
  );
}

main().catch((e) => {
  throw e;
});
