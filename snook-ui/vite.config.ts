import { defineConfig } from "vite";
import react from "@vitejs/plugin-react";

export default defineConfig({
  plugins: [react()],
  server: {
    port: 5173,
    // The API runs separately during development. Proxying keeps the browser
    // on one origin so CORS is not part of the local loop.
    proxy: {
      "/v1": { target: "http://localhost:8081", changeOrigin: true },
    },
  },
});
