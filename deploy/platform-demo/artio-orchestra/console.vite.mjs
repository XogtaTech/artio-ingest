// Artio Orchestra's console opens this estate's project. A console after v1.8.0 takes its name
// from VITE_ARTIO_ORCHESTRA_PROJECT (estate.sh). v1.8.0 has "finance" written in it: that word is
// replaced as the page is served, and no file of Artio Orchestra's is changed.
// This file can go when the estate no longer runs v1.8.0.
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";

export default async (env) => {
  const ui = process.cwd(); // artio-orchestra/ui, where npm starts it
  const vite = await import(pathToFileURL(createRequire(ui + "/").resolve("vite")));
  const own = await vite.loadConfigFromFile(env, undefined, ui);
  const project = JSON.stringify(process.env.VITE_ARTIO_ORCHESTRA_PROJECT);
  return vite.mergeConfig(own.config, {
    plugins: [{
      name: "this-estates-project",
      enforce: "pre",
      transform: (code, id) => (id.endsWith("/src/App.tsx") ? code.replaceAll('useState("finance")', `useState(${project})`) : null),
    }],
  });
};
