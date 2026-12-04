// Prints the package.json for the node_modules the bundled server loads at
// runtime: the same externals the server bundle leaves out (and the desktop and
// CLI packaging install), pinned to the versions installed in this checkout.
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import { selectCliRuntimeExternalDependencies } from "../../../scripts/lib/cli-external-packages.ts";

const serverDir = NodePath.resolve(import.meta.dirname, "../../server");
const manifest = JSON.parse(NodeFS.readFileSync(NodePath.join(serverDir, "package.json"), "utf8"));
const dependencies = Object.fromEntries(
  Object.keys(selectCliRuntimeExternalDependencies(manifest.dependencies)).map((name) => {
    const installed = NodePath.join(serverDir, "node_modules", name, "package.json");
    return [name, JSON.parse(NodeFS.readFileSync(installed, "utf8")).version];
  }),
);
console.log(
  JSON.stringify({ name: "t3-swift-server-runtime", private: true, dependencies }, null, 2),
);
