// Single entry point for the compiled runtime shipped with qm.
const [command] = process.argv.splice(2, 1);
switch (command) {
  case "desktop": await (await import("./desktop.js")).serveDesktop(); break;
  case "setup": await import("./setup.js"); break;
  case "mcp": await import("./index.js"); break;
  case "http": await import("./http.js"); break;
  case "worker": await import("./worker.js"); break;
  case "ingest": await (await import("./ingest.js")).ingest(); break;
  case "context": await (await import("./operations.js")).cli(command); break;
  case "roots": await (await import("./operations.js")).cli(command); break;
  case "profile":
  case "memory":
  case "sessions":
  case "intent": await (await import("./operations.js")).cli(command); break;
  case "forget-origin": await (await import("./operations.js")).cli(command); break;
  case "search": await import("./search.js"); break;
  default: throw new Error("Expected setup, mcp, http, worker, ingest or search");
}
export {};
