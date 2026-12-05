import { fileURLToPath } from "node:url";
import type { Connect, Plugin, ProxyOptions } from "vite";
import { defineConfig } from "vite";
import solid from "vite-plugin-solid";

const upstream = process.env.HARNESS_UPSTREAM ?? "http://localhost:4100";

// The server's host and origin guards compare against the browser-facing host, so the proxy must
// forward the incoming Host header instead of rewriting it to the upstream's.
const forward: ProxyOptions = {
  target: upstream,
  configure: (proxy) => {
    proxy.on("proxyReq", (proxyReq, req) => {
      if (req.headers.host) proxyReq.setHeader("host", req.headers.host);
    });
    proxy.on("proxyReqWs", (proxyReq, req) => {
      if (req.headers.host) proxyReq.setHeader("host", req.headers.host);
    });
  },
};

const proxy = {
  "/api": forward,
  // The MCP endpoint checks the host against the backend's own port, not the browser origin.
  "/mcp": { target: upstream, changeOrigin: true },
  "/ws": { ...forward, ws: true },
};

const here = (path: string): string => fileURLToPath(new URL(path, import.meta.url));

const documentHeaders = {
  "Content-Security-Policy": "frame-ancestors 'none'",
  "X-Frame-Options": "DENY",
  "Referrer-Policy": "no-referrer",
};

function shellHeaders(): Plugin {
  const apply: Connect.NextHandleFunction = (req, res, next) => {
    if (req.url?.split("?", 1)[0] === "/") {
      const current = res.getHeader("Content-Security-Policy");
      const directives = (Array.isArray(current) ? current.join("; ") : String(current ?? ""))
        .split(";")
        .map((directive) => directive.trim())
        .filter((directive) => directive && !/^frame-ancestors\b/i.test(directive));
      directives.push("frame-ancestors 'none'");
      res.setHeader("Content-Security-Policy", directives.join("; "));
      res.setHeader("X-Frame-Options", documentHeaders["X-Frame-Options"]);
      res.setHeader("Referrer-Policy", documentHeaders["Referrer-Policy"]);
    }
    next();
  };
  return {
    name: "shell-document-security-headers",
    configureServer(server: { middlewares: { use: (fn: typeof apply) => void } }) {
      server.middlewares.use(apply);
    },
    configurePreviewServer(server: { middlewares: { use: (fn: typeof apply) => void } }) {
      server.middlewares.use(apply);
    },
  };
}

export default defineConfig({
  plugins: [shellHeaders(), solid()],
  resolve: {
    alias: {
      // The shared schemas live in code/ and import "zod" from there; one copy keeps the bundle small
      // and the schema types identical.
      "@shared": here("../code/src/shared"),
      zod: here("node_modules/zod"),
    },
  },
  // The design tokens and the shared schemas sit outside ui/.
  server: { port: 5173, proxy, fs: { allow: [here("..")] } },
  preview: { port: 4173, proxy },
  build: { target: "es2022", cssCodeSplit: false },
});
