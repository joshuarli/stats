import solid from "@solidjs/vite-plugin";
import { defineConfig } from "vite";
import { dashboardRolldownOptions } from "./scripts/dashboard-build.ts";
import { servedDocs } from "./scripts/served-docs.mjs";

export default defineConfig({
  plugins: [solid(), servedDocs()],
  build: { outDir: ".cloudflare/native-assets", emptyOutDir: true, rolldownOptions: dashboardRolldownOptions }
});
