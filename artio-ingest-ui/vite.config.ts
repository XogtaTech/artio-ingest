import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";
import pkg from "./package.json";

export default defineConfig({
  plugins: [react()],
  // The About panel states a version. Reading it from package.json means it
  // cannot drift from what was actually built.
  define: { __APP_VERSION__: JSON.stringify(pkg.version) },
  server: {
    port: 5173,
    // Fail rather than slide to the next free port. 5173 is the default for
    // every Vite project on the machine, and moving quietly to 5174 means the
    // browser tab someone already has open on 5173 keeps showing a different
    // application — which is not obviously the wrong one, because it is also a
    // pipeline tool with a left-hand nav.
    strictPort: true,
    // The API runs separately during development. Proxying keeps the browser
    // on one origin so CORS is not part of the local loop.
    proxy: {
      // The authoring API; the platform demo starts it on the port its
      // ports.sh recorded and says where in ARTIO_INGEST_API.
      "/v1": { target: process.env.ARTIO_INGEST_API ?? "http://localhost:8081", changeOrigin: true },
    },
  },
});
