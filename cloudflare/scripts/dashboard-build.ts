import type { BuildEnvironmentOptions } from "vite";

export const dashboardRolldownOptions: NonNullable<BuildEnvironmentOptions["rolldownOptions"]> = {
  output: { codeSplitting: { groups: [{ name: "dashboard-core", test: /\/src\/client\/(?:state\.ts|components\/sort\.tsx)$/ }] } }
};
