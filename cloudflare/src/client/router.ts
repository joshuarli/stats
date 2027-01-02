import { createRouter, hashHistory } from "@solidjs/router";
import { lazy } from "solid-js";
import { FleetPage } from "./pages/FleetPage";

const HostPage = lazy(() => import("./pages/HostPage").then(module => ({ default: module.HostPage })));
const ServicesPage = lazy(() => import("./pages/project/NativeServices").then(module => ({ default: module.NativeServicesPage })));
const ServicePage = lazy(() => import("./pages/project/NativeProjects").then(module => ({ default: module.NativeServicePage })));
const GalleryPage = lazy(() => import("./pages/GalleryPage").then(module => ({ default: module.GalleryPage })));
const NotFoundPage = lazy(() => import("./pages/NotFoundPage").then(module => ({ default: module.NotFoundPage })));

export const Router = createRouter({
  routes: [
    { path: "/", component: FleetPage },
    { path: "/host/:hostId", component: HostPage, matchFilters: { hostId: /^h_[0-9a-f]{32}$/ } },
    { path: "/services", component: ServicesPage },
    { path: "/service/:serviceName", component: ServicePage, matchFilters: { serviceName: /^[a-z][a-z0-9-]{0,31}$/ } },
    { path: "/gallery", component: GalleryPage },
    { path: "*404", component: NotFoundPage }
  ],
  history: hashHistory()
});
